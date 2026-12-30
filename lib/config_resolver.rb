# frozen_string_literal: true

require_relative "engine_error"
require_relative "ui"

# -- ConfigResolver ---------------------------------------------------------

# The RESOLUTION pipeline, extracted from CLIOptions: merges the config file
# and the selected model profile over the opts hash the CLI flags parsed.
# Precedence for every setting is CLI flag > config file > built-in default -
# a flag already in opts wins (each config line only fills a value the flag
# left unset) and a config-only setting has no flag. The opts hash is mutated
# in place and returned, exactly as the pipeline it replaces did.
class ConfigResolver
  def initialize(config)
    @config = config
  end

  # Resolve the selected profile, track it for /models and /model, merge every
  # config-derived setting, then validate what a conversation run needs.
  def resolve(opts)
    profile = resolve_profile(opts)
    apply_profile_tracking(opts, profile)
    apply_config(opts, profile)
    validate!(opts)

    opts
  end

  private

  # Resolve the selected model profile from the config. A model is selected
  # from configured profiles only: no profiles is a config error at resolve.
  def resolve_profile(opts)
    # --list-sessions and --delete-session act on saved sessions without ever
    # contacting a model, so they skip profile resolution entirely.
    return nil if opts[:list_sessions] || opts[:delete_session]

    @config.resolve_profile(opts[:model])
  end

  # Expose the configured profiles so /models can list them and /model can
  # switch between them at runtime. The SELECTION is tracked separately
  # (options[:active_profile_id]) for persistence. It stays nil when the config
  # default is what is used: a null value in a session means "use whatever the
  # config default is", so sessions keep working if the default changes later.
  def apply_profile_tracking(opts, profile)
    opts[:model_profiles] = @config.models
    opts[:default_profile_id] = @config.default_profile_id
    explicit_model = !opts[:model].nil? && !opts[:model].to_s.strip.empty?
    default_key    = @config.default_profile_id
    using_default = profile && !explicit_model &&
      (default_key.nil? ||
       profile[:id] == default_key)
    opts[:active_profile_id] = (using_default || profile.nil?) ? nil : profile[:id]
  end

  # The config-derived defaults. A CLI flag already in opts wins (each line
  # only fills a value the flag left unset); a config-only setting has no flag.
  def apply_config(opts, profile)
    # System prompt file: --system-file > config system_prompt_file >
    # built-in default (config/system_prompt.txt). issue #223: the config
    # references a FILE, it does not embed the prompt text in YAML.
    # The file is read on demand by Engine#build_system_prompt so a
    # later edit to it takes effect without a restart.
    opts[:system_file] ||= @config.system_prompt_file

    # issue #224: opt-in model self-check for unapproved shell commands
    # (advisory verdict in the consent dialog; never auto-approves).
    opts[:command_safety_check] = @config.command_safety_check_enabled
    # issue #695: registers the harness.restart tool for the run. Config-only:
    # relaunching into updated code is a per-project (development) stance.
    opts[:restart_tool] = @config.restart_tool?

    # issue #224 follow-up: initial command consent posture for the safety
    # check (MANUAL / AUTO-APPROVE; config-derived for the whole run).
    # Only effective with command_safety_check on.
    opts[:command_safety_auto_approve] = @config.command_safety_auto_approve_enabled

    # issue #389: the denylist half of command_safety_auto_approve. Config-only:
    # no live toggle and no session persistence (unlike the yolo posture).
    opts[:command_safety_denylist_safe_approve] =
      @config.command_safety_denylist_safe_approve_enabled

    # issue #221: initial YOLO posture (shell consent OFF for shell.run)
    # and whether the `!` bang syntax keeps its confirmation. Both default
    # to the conservative value (YOLO off, bang confirmation on).
    opts[:yolo] = @config.yolo_enabled?
    opts[:bang_requires_confirmation] = @config.bang_requires_confirmation?

    # issue #33: web.fetch private-address opt-in (default off). A user-side
    # posture only - the model cannot set it and no tool argument can.
    opts[:web_fetch_allow_private] = @config.web_fetch_allow_private?

    # issue #28: initial streaming posture. A profile's own 'streaming' key
    # wins over the global one (a server or proxy that mishandles a streamed
    # response can be opted out of per profile); /stream switches it live.
    opts[:stream] = if profile && !profile[:streaming].nil?
                      profile[:streaming]
                    else
                      @config.streaming_enabled?
                    end

    # issue #106: markdown rendering of the assistant answer. The --markdown flag
    # already set it true; otherwise the config 'markdown' key decides (default off).
    opts[:markdown] = @config.markdown_enabled? if opts[:markdown].nil?

    # The table-width basis: --markdown-width N > config 'markdown_max_width' >
    # nil (the renderer's default, 80% of the detected terminal).
    opts[:markdown_max_width] =
      @config.markdown_max_width if opts[:markdown_max_width].nil?

    # The reasoning display cap (issue #784): config 'reasoning_lines' > nil (no cap).
    # No CLI flag: /reasoning sets it at runtime and the session save keeps it.
    opts[:reasoning_lines] =
      @config.reasoning_lines if opts[:reasoning_lines].nil?

    # issue #48: external MCP servers. Config-only (no CLI flag - a server is a
    # declared, persistent setup, not a one-run toggle). An empty list means the
    # MCP code path never runs (the gem is not even loaded).
    opts[:mcp_servers] = @config.mcp_servers

    # issue #449: the tool-result image budget and the blob store dir.
    # Config-only (no CLI flag): a megabyte-scale budget is a persistent policy
    # of how this project is worked on, not something a single run should be
    # able to raise by typing a flag.
    opts[:mcp_image_limits] = @config.mcp_image_limits
    opts[:mcp_images_dir] = @config.mcp_images_dir

    # issue #385: dirs the YOLO posture never auto-covers. Config-only. nil (key
    # absent) = FileList's default (local/); an explicit list replaces it.
    opts[:protected_dirs] = @config.protected_dirs

    # issue #384: the standing grant on the working directory (default on).
    # Config-only (no CLI flag): it is a persistent property of how this project
    # is worked on, not a one-run toggle - and a run that starts with NO file
    # consent dialogs must not be reachable by a mistyped flag.
    opts[:grant_workdir] = @config.grant_workdir?

    opts[:compact_recent] ||= @config.compact_recent_messages
    opts[:compact_auto_threshold] = @config.compact_auto_threshold
    opts[:compact_max_size] = @config.compact_max_size
    opts[:compact_reserved] = @config.compact_reserved_tokens
    opts[:compact_traces_keep] = @config.compact_traces_keep

    # issue #458: how many output entries a resumed run redraws at startup.
    # Config-only (no CLI flag): it is a display preference of the project,
    # not a one-run toggle. nil = Engine' built-in default; 0 disables.
    opts[:resume_replay_entries] = @config.resume_replay_entries
    opts[:resume_replay_on_startup] = @config.resume_replay_on_startup?

    # issue #107: auto-save at every prompt boundary. Default true; the
    # --no-auto-save flag or config 'auto_save: false' disables it.
    opts[:auto_save] = !opts[:no_auto_save] && @config.auto_save_enabled

    # Retry settings come from the config file (retry: count/delay).
    # Missing values fall back to the built-in defaults in engine.rb.
    opts[:retry_count] = @config.retry_count
    opts[:retry_delay] = @config.retry_delay

    # issue #226: max tool-loop iterations for a turn (config key).
    # nil here lets Engine fall back to its built-in default.
    opts[:max_tool_iterations] = @config.max_tool_iterations

    # issue #435: max memory notes one store holds (config key). nil here
    # lets Memories fall back to its built-in default. Config-only: there is
    # no CLI flag (it is a store limit, not a per-run posture).
    opts[:max_memories] = @config.max_memories
    # issue #520 / #631: how deep a sub-agent may nest under its requester.
    # Config-only (no CLI flag): it bounds how wide one run's peer-to-peer
    # nesting tree may grow. nil here -> JobRegistry's built-in default.
    opts[:max_spawn_depth] = @config.max_spawn_depth
    # issue #630: the per-type sub-agent model profiles (a symbol-keyed hash of
    # explore:/spawn:/default -> profile id). Config-only (no CLI flag): which
    # model a sub-agent TYPE starts with is a property of how this project is
    # worked on, resolved in EngineFactory where the job's kind/launch are known.
    opts[:sub_agent_models] = @config.sub_agent_models
    # issue #622: the per-type sub-agent round budget (a symbol-keyed hash of
    # explore:/spawn:/default -> { max_iterations:, max_findings: }). Config-only
    # (no CLI flag): the budget a sub-agent TYPE runs under is a property of how
    # this project works, and SubAgent resolves it by the job's launch. nil entry
    # (a kind or key absent) -> SubAgent's built-in default for that value.
    opts[:sub_agent_limits] = @config.sub_agent_limits
    # issue #714: per-type LLM parameter overrides (config 'sub_agents.params',
    # explore:/spawn:/default -> { num_ctx: 32768, ... } keyed by the /param
    # names). Config-only; EngineFactory applies them to the sub-agent's own
    # session overrides, on top of whatever profile that type resolved to.
    opts[:sub_agent_params] = @config.sub_agent_params
    # issue #622: the master switch (config 'sub_agents.enabled', default true).
    # Config-only like the rest of the sub_agents block; when false the factory
    # denies may_spawn to every job, hiding the whole agent.* family.
    opts[:sub_agents_enabled] = @config.sub_agents_enabled?

    # OutputBuffer tail limits per task (issue #286): config-derived for the whole
    # run, read once like the palette. tail_memory bounds the tail in RAM; tasks_kept
    # is the registry's retention limit (issue #286 increment 1): its first consumer.
    opts[:output_tail_memory] = @config.output_tail_memory
    opts[:output_tasks_kept] = @config.output_tasks_kept

    # issue #551: the byte budget one tool result may occupy in the conversation.
    # Config-only (no CLI flag): the overflow it prevents cannot be repaired from
    # inside the run that caused it.
    opts[:output_result_bytes] = @config.output_result_bytes

    # issue #595: how many spill files one job keeps before the oldest are pruned.
    # Config-only for the same reason as the byte budget above.
    opts[:output_spill_keep] = @config.output_spill_keep

    # issue #303: rendered-output palette. CLI flag > config > default palette.
    # Validated HERE rather than when the Engine builds the palette, so a typo
    # is reported before the model is contacted (and --list-sessions, which
    # never builds an Engine, validates too).
    opts[:output_palette] ||= @config.output_palette_name
    UI::Palette.validate!(opts[:output_palette]) unless opts[:output_palette].nil?

    # issue #198: opt-in double-Enter submit for the multiline editor
    # (remote setups where no submit key reaches the terminal). Applied
    # to the shared UI::Editor switch so idle prompt AND mid-turn notes
    # honour it. Default off - Enter always inserts a newline.
    opts[:double_enter_submit] = @config.double_enter_submit_enabled

    # issue #298: the command Ctrl+G hands the buffer being typed to. Resolved
    # ONCE here so the precedence is stated in one place: CLI flag >
    # $HARNESS_EDITOR > config 'editor' > $EDITOR > $VISUAL.
    env_editor = UI::ExternalEditor.command(@config.editor_command)
    opts[:editor] = opts[:editor_cli] || env_editor
  end

  # A conversation run needs a model to talk to. -m supplies the profile ID;
  # without it a configured default_profile_id satisfies the need
  # (resolve_profile resolved that profile above). list/delete need no model.
  def validate!(opts)
    return if opts[:list_sessions] || opts[:delete_session]
    return if @config.models_configured?

    raise EngineError, "no model profiles configured - select one from 'models:'"
  end
end
