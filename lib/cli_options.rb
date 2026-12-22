# frozen_string_literal: true

require "optparse"

require_relative "harness_error"
require_relative "harness_config"
require_relative "ui"

# -- CLIOptions -----------------------------------------------------------

# Resolves the run's options from ARGV: parse the CLI flags, then merge the
# config file and the active model profile over them. Precedence for every
# setting is: CLI flag > config file > built-in. Extracted from CLI so CLI
# stays about running a session and this class owns argument parsing.
class CLIOptions
  def self.parse
    new.parse
  end

  def parse
    opts = parse_argv
    resolve_workdir(opts)

    # Load the YAML config file (models, default_profile_id, compact, system).
    config = HarnessConfig.load(opts[:config_path], opts[:workdir])

    profile = resolve_profile(opts, config)
    apply_profile_tracking(opts, profile, config)
    apply_config(opts, config, profile)
    validate!(opts, config)

    opts
  end

  private

  # The CLI flag table. Each flag writes straight into opts; the config merge
  # happens later so a flag can win over the config file.
  def parse_argv
    opts = {}

    parser = OptionParser.new do |o|
      o.banner = "Usage: harness.rb [options]"
      o.separator("")
      o.on(
        "-c FILE",
        "--config FILE",
        "Path to the YAML config file. Lookup order: -c, $HARNESS_CONFIG, " \
          "<workdir>/.harness/config.yml, ~/.config/harness/config.yml " \
          "(issue #260). On first run the template is written to the user " \
          "home config when no config file exists yet.") do |v|
        opts[:config_path] = v
      end
      o.on("-m MODEL", "--model MODEL", "Model name (required)") { |v| opts[:model] = v }
      o.on(
        "--system-file FILE",
        "Use this file as the system prompt (overrides config / built-in)") do |v|
        opts[:system_file] = v
      end
      o.on(
        "-d DIR",
        "--workdir DIR",
        "Working directory; all file paths are relative to it") do |v|
        opts[:workdir] = v
      end
      o.on(
        "-r ID",
        "--resume ID",
        "Resume a saved session by id (see /sessions)") { |v| opts[:resume] = v }
      o.on(
        "--continue",
        "Resume the newest saved session for this workdir (issue #107). " \
          "Equivalent to --resume <id> with the most recent id.") do
        opts[:continue] = true
      end
      o.on(
        "--list-sessions",
        "List saved sessions and exit (no model needed)") { |v| opts[:list_sessions] = v }
      o.on(
        "--delete-session ID",
        "Delete one saved session by id and exit (no model needed). The whole " \
          "session directory (conversation, log, history) is removed; there is " \
          "no undo, so /sessions first to see the id (issue #279).") do |v|
        opts[:delete_session] = v
      end
      o.on(
        "--acp",
        "Run as an Agent Client Protocol (ACP) agent on stdio: JSON-RPC 2.0 " \
          "in, JSON-RPC out, nothing else on stdout (issue #756).") do
        opts[:acp] = true
      end
      o.on(
        "--relaunch-file FILE",
        "The bin/harness launcher's per-invocation relaunch handoff file " \
          "(issue #695, #727). The previous run's session id, reason and note " \
          "are read from it, and a run asked to relaunch overwrites it on its " \
          "way out. Set by the launcher; nothing else needs to pass it.") { |v|
        opts[:relaunch_file] = v
      }
      o.on(
        "--no-auto-save",
        "Disable periodic auto-save of the session at prompt boundaries " \
          "(issue #107). Overrides the config 'auto_save' key.") do
        opts[:no_auto_save] = true
      end
      o.on(
        "-v",
        "--verbose",
        "Show full prompt and raw response") { |v| opts[:verbose] = v }
      o.on(
        "-p NAME",
        "--palette NAME",
        "Output palette for rendered lines (issue #303): " \
          "#{UI::Palette.names.join(', ')}. 'none' is the same as --no-color.") do |v|
        opts[:output_palette] = v
      end
      o.on(
        "--no-color",
        "Render every line in the terminal's own color (palette 'none').") do
        opts[:output_palette] = "none"
      end
      o.on(
        "--markdown",
        "Render the assistant's answer as markdown (issue #106): headings, " \
          "bold/italic, inline code and tables get ANSI styling. Off by default.") do
        opts[:markdown] = true
      end
      o.on(
        "--markdown-width N",
        "Column basis for markdown tables (issue #106): a table is sized to " \
          "fit N columns (clamped to the terminal width). Without it the basis " \
          "is 80% of the detected terminal width (capped for prose). A percentage " \
          "(85%) is accepted as well and kept as the RAW form, because a sink with " \
          "no column count of its own can only lay out from a percentage. Only " \
          "meaningful with --markdown / 'markdown:' in the config.") do |v|
        opts[:markdown_max_width] = v.to_s.match?(/\A\d+%\z/) ? v.to_s : Integer(v)
      rescue ArgumentError, TypeError
        raise HarnessError,
          "--markdown-width needs a column count or a percentage, got: #{v}"
      end
      o.on(
        "--editor CMD",
        "Command that opens an external editor for the buffer being typed " \
          "(Ctrl+G at the prompt, issue #298). Overrides the config 'editor' " \
          "key, $HARNESS_EDITOR and $EDITOR/$VISUAL.") do |v|
        opts[:editor_cli] = v
      end
      o.on("-h", "--help") { puts o; exit }
    end
    parser.parse!

    opts
  end

  # Resolve the working directory first (config discovery depends on it).
  def resolve_workdir(opts)
    opts[:workdir] ||= Dir.pwd
    opts[:workdir] = File.expand_path(opts[:workdir])

    unless File.directory?(opts[:workdir])
      raise HarnessError, "working directory does not exist: #{opts[:workdir]}"
    end
  end

  # Resolve the selected model profile from the config. A model is selected
  # from configured profiles only: no profiles is a config error at resolve.
  def resolve_profile(opts, config)
    # --list-sessions and --delete-session act on saved sessions without ever
    # contacting a model, so they skip profile resolution entirely.
    return nil if opts[:list_sessions] || opts[:delete_session]

    config.resolve_profile(opts[:model])
  end

  # Expose the configured profiles so /models can list them and /model can
  # switch between them at runtime. The SELECTION is tracked separately
  # (options[:active_profile_id]) for persistence. It stays nil when the config
  # default is what is used: a null value in a session means "use whatever the
  # config default is", so sessions keep working if the default changes later.
  def apply_profile_tracking(opts, profile, config)
    opts[:model_profiles] = config.models
    opts[:default_profile_id] = config.default_profile_id
    explicit_model = !opts[:model].nil? && !opts[:model].to_s.strip.empty?
    default_key    = config.default_profile_id
    using_default = profile && !explicit_model &&
      (default_key.nil? ||
       profile[:id] == default_key)
    opts[:active_profile_id] = (using_default || profile.nil?) ? nil : profile[:id]
  end

  # The config-derived defaults. A CLI flag already in opts wins (each line
  # only fills a value the flag left unset); a config-only setting has no flag.
  def apply_config(opts, config, profile)
    # System prompt file: --system-file > config system_prompt_file >
    # built-in default (config/system_prompt.txt). issue #223: the config
    # references a FILE, it does not embed the prompt text in YAML.
    # The file is read on demand by Harness#build_system_prompt so a
    # later edit to it takes effect without a restart.
    opts[:system_file] ||= config.system_prompt_file

    # issue #224: opt-in model self-check for unapproved shell commands
    # (advisory verdict in the consent dialog; never auto-approves).
    opts[:command_safety_check] = config.command_safety_check_enabled
    # issue #695: registers the harness.restart tool for the run. Config-only:
    # relaunching into updated code is a per-project (development) stance.
    opts[:restart_tool] = config.restart_tool?

    # issue #224 follow-up: initial command consent posture for the safety
    # check (MANUAL / AUTO-APPROVE; config-derived for the whole run).
    # Only effective with command_safety_check on.
    opts[:command_safety_auto_approve] = config.command_safety_auto_approve_enabled

    # issue #389: the denylist half of command_safety_auto_approve. Config-only:
    # no live toggle and no session persistence (unlike the yolo posture).
    opts[:command_safety_denylist_safe_approve] =
      config.command_safety_denylist_safe_approve_enabled

    # issue #221: initial YOLO posture (shell consent OFF for run.command)
    # and whether the `!` bang syntax keeps its confirmation. Both default
    # to the conservative value (YOLO off, bang confirmation on).
    opts[:yolo] = config.yolo_enabled?
    opts[:bang_requires_confirmation] = config.bang_requires_confirmation?

    # issue #33: web.fetch private-address opt-in (default off). A user-side
    # posture only - the model cannot set it and no tool argument can.
    opts[:web_fetch_allow_private] = config.web_fetch_allow_private?

    # issue #28: initial streaming posture. A profile's own 'streaming' key
    # wins over the global one (a server or proxy that mishandles a streamed
    # response can be opted out of per profile); /stream switches it live.
    opts[:stream] = if profile && !profile[:streaming].nil?
                      profile[:streaming]
                    else
                      config.streaming_enabled?
                    end

    # issue #106: markdown rendering of the assistant answer. The --markdown flag
    # already set it true; otherwise the config 'markdown' key decides (default off).
    opts[:markdown] = config.markdown_enabled? if opts[:markdown].nil?

    # The table-width basis: --markdown-width N > config 'markdown_max_width' >
    # nil (the renderer's default, 80% of the detected terminal).
    opts[:markdown_max_width] =
      config.markdown_max_width if opts[:markdown_max_width].nil?

    # The reasoning display cap (issue #784): config 'reasoning_lines' > nil (no cap).
    # No CLI flag: /reasoning sets it at runtime and the session save keeps it.
    opts[:reasoning_lines] =
      config.reasoning_lines if opts[:reasoning_lines].nil?

    # issue #48: external MCP servers. Config-only (no CLI flag - a server is a
    # declared, persistent setup, not a one-run toggle). An empty list means the
    # MCP code path never runs (the gem is not even loaded).
    opts[:mcp_servers] = config.mcp_servers

    # issue #449: the tool-result image budget and the blob store dir.
    # Config-only (no CLI flag): a megabyte-scale budget is a persistent policy
    # of how this project is worked on, not something a single run should be
    # able to raise by typing a flag.
    opts[:mcp_image_limits] = config.mcp_image_limits
    opts[:mcp_images_dir] = config.mcp_images_dir

    # issue #385: dirs the YOLO posture never auto-covers. Config-only. nil (key
    # absent) = FileList's default (local/); an explicit list replaces it.
    opts[:protected_dirs] = config.protected_dirs

    # issue #384: the standing grant on the working directory (default on).
    # Config-only (no CLI flag): it is a persistent property of how this project
    # is worked on, not a one-run toggle - and a run that starts with NO file
    # consent dialogs must not be reachable by a mistyped flag.
    opts[:grant_workdir] = config.grant_workdir?

    opts[:compact_recent] ||= config.compact_recent_messages
    opts[:compact_auto_threshold] = config.compact_auto_threshold
    opts[:compact_max_size] = config.compact_max_size
    opts[:compact_reserved] = config.compact_reserved_tokens
    opts[:compact_traces_keep] = config.compact_traces_keep

    # issue #458: how many output entries a resumed run redraws at startup.
    # Config-only (no CLI flag): it is a display preference of the project,
    # not a one-run toggle. nil = Harness' built-in default; 0 disables.
    opts[:resume_replay_entries] = config.resume_replay_entries
    opts[:resume_replay_on_startup] = config.resume_replay_on_startup?

    # issue #107: auto-save at every prompt boundary. Default true; the
    # --no-auto-save flag or config 'auto_save: false' disables it.
    opts[:auto_save] = !opts[:no_auto_save] && config.auto_save_enabled

    # Retry settings come from the config file (retry: count/delay).
    # Missing values fall back to the built-in defaults in harness.rb.
    opts[:retry_count] = config.retry_count
    opts[:retry_delay] = config.retry_delay

    # issue #226: max tool-loop iterations for a turn (config key).
    # nil here lets Harness fall back to its built-in default.
    opts[:max_tool_iterations] = config.max_tool_iterations

    # issue #435: max memory notes one store holds (config key). nil here
    # lets Memories fall back to its built-in default. Config-only: there is
    # no CLI flag (it is a store limit, not a per-run posture).
    opts[:max_memories] = config.max_memories
    # issue #520 / #631: how deep a sub-agent may nest under its requester.
    # Config-only (no CLI flag): it bounds how wide one run's peer-to-peer
    # nesting tree may grow. nil here -> JobRegistry's built-in default.
    opts[:max_spawn_depth] = config.max_spawn_depth
    # issue #630: the per-type sub-agent model profiles (a symbol-keyed hash of
    # explore:/spawn:/default -> profile id). Config-only (no CLI flag): which
    # model a sub-agent TYPE starts with is a property of how this project is
    # worked on, resolved in HarnessFactory where the job's kind/launch are known.
    opts[:sub_agent_models] = config.sub_agent_models
    # issue #622: the per-type sub-agent round budget (a symbol-keyed hash of
    # explore:/spawn:/default -> { max_iterations:, max_findings: }). Config-only
    # (no CLI flag): the budget a sub-agent TYPE runs under is a property of how
    # this project works, and SubAgent resolves it by the job's launch. nil entry
    # (a kind or key absent) -> SubAgent's built-in default for that value.
    opts[:sub_agent_limits] = config.sub_agent_limits
    # issue #714: per-type LLM parameter overrides (config 'sub_agents.params',
    # explore:/spawn:/default -> { num_ctx: 32768, ... } keyed by the /param
    # names). Config-only; HarnessFactory applies them to the sub-agent's own
    # session overrides, on top of whatever profile that type resolved to.
    opts[:sub_agent_params] = config.sub_agent_params
    # issue #622: the master switch (config 'sub_agents.enabled', default true).
    # Config-only like the rest of the sub_agents block; when false the factory
    # denies may_spawn to every job, hiding the whole agent.* family.
    opts[:sub_agents_enabled] = config.sub_agents_enabled?

    # OutputBuffer tail limits per task (issue #286): config-derived for the whole
    # run, read once like the palette. tail_memory bounds the tail in RAM; tasks_kept
    # is the registry's retention limit (issue #286 increment 1): its first consumer.
    opts[:output_tail_memory] = config.output_tail_memory
    opts[:output_tasks_kept] = config.output_tasks_kept

    # issue #551: the byte budget one tool result may occupy in the conversation.
    # Config-only (no CLI flag): the overflow it prevents cannot be repaired from
    # inside the run that caused it.
    opts[:output_result_bytes] = config.output_result_bytes

    # issue #595: how many spill files one job keeps before the oldest are pruned.
    # Config-only for the same reason as the byte budget above.
    opts[:output_spill_keep] = config.output_spill_keep

    # issue #303: rendered-output palette. CLI flag > config > default palette.
    # Validated HERE rather than when the Harness builds the palette, so a typo
    # is reported before the model is contacted (and --list-sessions, which
    # never builds a Harness, validates too).
    opts[:output_palette] ||= config.output_palette_name
    UI::Palette.validate!(opts[:output_palette]) unless opts[:output_palette].nil?

    # issue #198: opt-in double-Enter submit for the multiline editor
    # (remote setups where no submit key reaches the terminal). Applied
    # to the shared UI::Editor switch so idle prompt AND mid-turn notes
    # honour it. Default off - Enter always inserts a newline.
    opts[:double_enter_submit] = config.double_enter_submit_enabled

    # issue #298: the command Ctrl+G hands the buffer being typed to. Resolved
    # ONCE here so the precedence is stated in one place: CLI flag >
    # $HARNESS_EDITOR > config 'editor' > $EDITOR > $VISUAL.
    env_editor = UI::ExternalEditor.command(config.editor_command)
    opts[:editor] = opts[:editor_cli] || env_editor
  end

  # A conversation run needs a model to talk to. -m supplies the profile ID;
  # without it a configured default_profile_id satisfies the need
  # (resolve_profile resolved that profile above). list/delete need no model.
  def validate!(opts, config)
    return if opts[:list_sessions] || opts[:delete_session]
    return if config.models_configured?

    raise HarnessError, "no model profiles configured - select one from 'models:'"
  end
end
