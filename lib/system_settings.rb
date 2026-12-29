# frozen_string_literal: true

require_relative "ui/palette"
require_relative "model_profile"

# -- SystemSettings -------------------------------------------------------
# Typed view + behavior layer over the resolved CLI options hash it OWNS;
# one access route (named accessors only) and posture rationale: doc/system_settings_design.md
class SystemSettings
  # How many entries of the run record a session saves and a resumed run
  # redraws. 0 disables the run record entirely.
  DEFAULT_RESUME_REPLAY_ENTRIES = 30

  # Built-ins for config keys that stay nil when nothing is configured;
  # a harness.md turn can read these values as-is.
  DEFAULT_MAX_TOOL_ITERATIONS = 200
  DEFAULT_COMPACT_MAX_SIZE    = 500
  # Verbatim tail retained after a summary so exact file contents survive.
  DEFAULT_COMPACT_RECENT_MESSAGES = 6
  # 100 or higher disables auto-compaction.
  DEFAULT_COMPACT_AUTO_THRESHOLD  = 88
  # Absolute headroom keeps the same room for the summary call regardless
  # of window size; a percentage would shrink it on small windows.
  DEFAULT_COMPACT_RESERVED_TOKENS = 8192

  # Config read once and never rewritten: the run's owner (CLI) and TurnEngine
  # access these by name; nothing else needs them.
  STATIC_KEYS = %i[
    system_file
    step_display
    max_tool_iterations
    compact_recent
    compact_auto_threshold
    compact_reserved
    compact_max_size
    compact_traces_keep
    auto_save
    mcp_images_dir
    verbose
    web_fetch_allow_private
    bang_requires_confirmation
    retry_count
    retry_delay
    max_memories
    max_spawn_depth
    default_profile_id
    mcp_image_limits
    output_tail_memory
    output_tasks_kept
    output_result_bytes
    output_spill_keep
    markdown_max_width
    workdir
    editor
    double_enter_submit
    protected_dirs
  ].freeze

  # The model SELECTION: the PROFILE ID the CLI chose with -m/--model
  # (nil = use the config default profile). A profile id, never a model.
  SELECTION_KEYS = %i[
    active_profile_id
  ].freeze

  STATIC_KEYS.each do |name|
    define_method(name) { @options[name] }
  end

  SELECTION_KEYS.each do |name|
    define_method(name) { @options[name] }
  end

  # A hand-built hash (specs, library users) works the same way a CLI-resolved one does.
  def self.from_options(options)
    new(options)
  end

  def initialize(options)
    @options = options
    # The palette is the one value resolved (not just passed through): it is
    # validated here so every route (CLI, /palette, resume) shares the name check.
    @output_palette = UI::Palette.fetch(options[:output_palette])
  end

  # -- Static config with a resolved default -------------------------------

  def resume_replay_entries
    entries = @options[:resume_replay_entries]
    entries.nil? ? DEFAULT_RESUME_REPLAY_ENTRIES : entries.to_i
  end

  # Whether a resumed run redraws the saved tail at startup (config
  # resume.replay_on_startup, default ON). Only an explicit false turns the
  # automatic redraw off; /replay still shows the record whatever this says.
  def resume_replay_on_startup?
    @options.fetch(:resume_replay_on_startup, true) != false
  end

  def max_tool_iterations
    value = @options[:max_tool_iterations]
    value.nil? ? DEFAULT_MAX_TOOL_ITERATIONS : value.to_i
  end

  def compact_recent_messages
    value = @options[:compact_recent]
    value.nil? ? DEFAULT_COMPACT_RECENT_MESSAGES : value.to_i
  end

  def compact_auto_threshold
    value = @options[:compact_auto_threshold]
    value.nil? ? DEFAULT_COMPACT_AUTO_THRESHOLD : value.to_i
  end

  def compact_reserved_tokens
    value = @options[:compact_reserved]
    value.nil? ? DEFAULT_COMPACT_RESERVED_TOKENS : value.to_i
  end

  def compact_max_size
    value = @options[:compact_max_size]
    value.nil? ? DEFAULT_COMPACT_MAX_SIZE : value.to_i
  end

  # Config 'auto_save' is folded to a boolean by cli_options (nil -> true);
  # the accessor keeps HarnessConfig's coercion: only exactly true is on.
  def auto_save_enabled?
    @options[:auto_save] == true
  end

  # A hand-built options hash gets the same default the config would: an
  # explicit false is the only thing that turns the standing grant off.
  def grant_workdir?
    @options.fetch(:grant_workdir, true) != false
  end

  # -- Shared model catalogue ----------------------------------------------

  def model_profiles
    # The catalogue is normalized to ModelProfile here (the one boundary raw
    # profile hashes cross), so every consumer reads a strict value object.
    @model_profiles ||= Array(@options[:model_profiles]).map do |entry|
      next entry if entry.is_a?(ModelProfile)

      ModelProfile.new(entry)
    end
  end

  # The catalogue is run-wide; applying a profile to one agent's ModelConfig is
  # that TurnEngine' job, not a settings mutation.
  def find_profile(id)
    model_profiles.find { |p| p.id == id }
  end

  # The declared MCP servers (config 'mcp_servers:'), or nil when none.
  def mcp_servers
    @options[:mcp_servers]
  end

  # Servers a client published over the wire (ACP session/new mcpServers):
  # appended to the declared list so every job built from now on loads them.
  # Deduped by name - a name already declared (config first, then earlier
  # wire entries) keeps the first entry. Returns the servers that were added.
  def add_mcp_servers(list)
    declared = (@options[:mcp_servers] ||= [])
    accepted = []
    Array(list).each do |server|
      name = server[:name]
      next if declared.any? { |entry| entry[:name] == name }

      declared << server
      accepted << server
    end
    accepted
  end

  # The per-type sub-agent model profiles (issue #630): a symbol-keyed hash naming
  # a profile id for each of explore / spawn / default. Empty when nothing is
  # configured (the run-wide profile is then used for every sub-agent). TurnEngineFactory
  # resolves an id against #find_profile and falls back to the run default with a
  # warning when it names no configured profile.
  def sub_agent_models
    @options[:sub_agent_models] || {}
  end

  # The per-type sub-agent round budget (issue #622): a symbol-keyed hash
  # { explore:, spawn:, default: } each a { max_iterations:, max_findings: }
  # mapping. Empty when nothing is configured - SubAgent then uses its built-in
  # default for every kind. Resolved by the job's LAUNCH (:explore / :spawn),
  # the same axis sub_agent_models is keyed on.
  def sub_agent_limits
    @options[:sub_agent_limits] || {}
  end

  # The per-type sub-agent parameter overrides (issue #714): a symbol-keyed
  # hash { explore:, spawn:, default: } each a parameter mapping keyed by the
  # /param names. Empty when nothing is configured. Resolved by the job's
  # LAUNCH, the same axis sub_agent_models is keyed on; applied by TurnEngineFactory.
  def sub_agent_params
    @options[:sub_agent_params] || {}
  end

  # The master switch for sub-agent usage (config 'sub_agents.enabled',
  # default ON): when OFF, TurnEngineFactory forces may_spawn false for every
  # job, so no agent.* tool is offered and no peer can start. An explicit
  # false is the only thing that turns it off.
  def sub_agents_enabled?
    @options.fetch(:sub_agents_enabled, true) != false
  end

  # -- Self-relaunch (issue #695) --------------------------------------------

  # Config 'restart_tool': registers the harness.restart tool for this run.
  # Off by default - relaunching into updated code is a development stance,
  # not something every deployment of the harness should offer the model.
  def restart_tool?
    @options[:restart_tool] == true
  end

  # Served over ACP (#794): CLI#run returns at run_acp, so no relaunch
  # handshake runs and no launcher loops. Gates the harness.restart tool.
  def acp?
    @options[:acp] == true
  end

  # The relaunch request itself: run-wide mutable state, set by the
  # harness.restart tool; CommandHandler#exiting? reads it so the run ends
  # like an /exit, and CLI#run turns it into the EXIT_RELAUNCH status. It is
  # never saved with a session - the request belongs to the process that got it.
  # The note is the model's own briefing for the restarted run ("I was
  # mid-rebase of #42, re-run the suite first"); it rides the handoff file
  # into the restart prompt.
  attr_reader :relaunch_reason, :relaunch_note

  def request_relaunch!(reason = "manual", note = nil)
    @relaunch_reason = reason
    @relaunch_note   = note.to_s.strip.empty? ? nil : note.to_s.strip
  end

  def relaunch_requested?
    !@relaunch_reason.nil?
  end

  def clear_relaunch!
    @relaunch_reason = nil
  end

  # -- Consent posture -----------------------------------------------------

  def command_safety_check
    @options.fetch(:command_safety_check, false)
  end

  def command_safety_auto_approve
    @options.fetch(:command_safety_auto_approve, false)
  end

  def command_safety_auto_approve=(val)
    @options[:command_safety_auto_approve] = (val == true)
  end

  def command_safety_auto_approve_effective?
    command_safety_check && command_safety_auto_approve
  end

  # Config-only (no live toggle), not a third posture, meaningful only while the
  # safety check is on. Rationale: doc/denylist_safe_approve_design.md.
  def denylist_safe_approve?
    @options[:command_safety_denylist_safe_approve] == true
  end

  def denylist_safe_approve=(val)
    @options[:command_safety_denylist_safe_approve] = (val == true)
  end

  def yolo?
    @options[:yolo] == true
  end

  def yolo=(val)
    @options[:yolo] = (val == true)
  end

  def toggle_yolo
    self.yolo = !yolo?
    yolo_mode_label
  end

  def yolo_mode_label
    yolo? ? "YOLO ON" : "YOLO OFF"
  end

  def command_mode_label
    return "YOLO" if yolo?
    return "AUTO-APPROVE" if command_safety_auto_approve_effective?

    "MANUAL"
  end

  # The {command => verdict} cache #precheck_batch_safety writes and
  # CommandRunner reads. A named store (not a key both sides reach through the
  # raw hash) so the two consent consumers share one place.
  def safety_verdicts
    @options[:safety_verdicts]
  end

  def safety_verdicts=(val)
    @options[:safety_verdicts] = val
  end

  # -- Streaming posture ---------------------------------------------------

  def stream?
    @options[:stream] == true
  end

  def stream=(val)
    @options[:stream] = (val == true)
  end

  def toggle_stream
    self.stream = !stream?
    stream_mode_label
  end

  # Badge label only when streaming is ON: the badge names a NON-default
  # posture (the same rule as YOLO / AUTO-APPROVE), and buffered is the default.
  def stream_mode_label
    stream? ? "STREAM" : nil
  end

  # -- Markdown rendering posture ------------------------------------------

  def markdown?
    @options[:markdown] == true
  end

  def markdown=(val)
    @options[:markdown] = (val == true)
  end

  def toggle_markdown
    self.markdown = !markdown?
    markdown? ? "MARKDOWN ON" : "MARKDOWN OFF"
  end

  # -- Reasoning display posture -------------------------------------------

  # How many wrapped console lines ONE reasoning (`plan:`) entry may take, in the
  # console and in a replay alike (issue #784). nil is no cap - the default, and
  # what `/reasoning on` sets - 0 shows none, and an Integer is the ceiling. The
  # record keeps the whole entry either way: this decides what is SHOWN.
  def reasoning_lines
    @options[:reasoning_lines]
  end

  # A count, not a switch: nil stays nil (no cap) and any number is floored at 0.
  def reasoning_lines=(val)
    @options[:reasoning_lines] = val.nil? ? nil : [val.to_i, 0].max
  end

  # The config seed for TurnEngine' per-conversation planning posture: read once
  # when the TurnEngine is built, never mutated here (settings carries no mutable
  # plan state - doc/system_settings_design.md).
  def plan_seed?
    @options[:plan] == true
  end

  # -- Output palette ------------------------------------------------------

  attr_reader :output_palette

  # Resolved and validated HERE so every route (CLI, /palette, resume) goes
  # through the same name check. 'none' paints nothing; nil resolves to default.
  def output_palette=(name)
    @output_palette = UI::Palette.fetch(name)
  end

  # -- Model catalogue/selection helpers (live params live in ModelConfig) --

  # The profile ID this RUN resolves to: what -m/--model chose, or the config
  # default when nothing was chosen. nil only when neither is set.
  def resolved_profile_id
    active_profile_id || default_profile_id
  end

  # Display only: the spinner, the modeline and the startup banner show a name,
  # never a bare id.
  def resolved_profile_name
    active_profile&.name || resolved_profile_id
  end

  # The profile the selection resolves to (nil when no model is selected or no
  # profile matches). TurnEngine reads its per-connection values from here.
  def active_profile
    find_profile(resolved_profile_id)
  end

  # Restore the session-persisted postures a resumed run saved; only the keys
  # the session carries are applied. Config-only postures are not touched.
  def restore_persisted(data)
    self.yolo    = data[:yolo] == true if data.key?(:yolo)
    self.stream  = data[:stream] == true if data.key?(:stream)
    self.markdown = data[:markdown] == true if data.key?(:markdown)
    self.reasoning_lines = data[:reasoning_lines] if data.key?(:reasoning_lines)
    # A stored palette name only has to be usable (a session saved by another
    # build may name a palette this one lacks) -> fall back to default.
    return unless data.key?(:output_palette)

    stored = data[:output_palette].to_s
    self.output_palette = UI::Palette.names.include?(stored) ? data[:output_palette] : nil
  end
end
