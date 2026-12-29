# frozen_string_literal: true

require_relative "queued_event"
require_relative "turn_engine"
require_relative "file_list"
require_relative "worker"
require_relative "reporting"
require_relative "command_runner"
require_relative "command"
require_relative "input_kind"

# Individual command classes.
require_relative "commands/grant_command"
require_relative "commands/clear_command"
require_relative "commands/dialog_command"
require_relative "commands/retry_command"
require_relative "commands/session_command"
require_relative "commands/session_clear_command"
require_relative "commands/compact_command"
require_relative "commands/ctx_command"
require_relative "commands/jobs_command"
require_relative "commands/about_command"
require_relative "commands/save_command"
require_relative "commands/reasoning_command"
require_relative "commands/replay_command"
require_relative "commands/sessions_command"
require_relative "commands/tools_command"
require_relative "commands/tag_command"
require_relative "commands/mcp_command"
require_relative "commands/models_command"
require_relative "commands/model_command"
require_relative "commands/param_command"
require_relative "commands/help_command"
require_relative "commands/exit_command"
require_relative "commands/yolo_command"
require_relative "commands/palette_command"
require_relative "commands/stream_command"
require_relative "commands/skills_command"
require_relative "commands/markdown_command"
require_relative "commands/memory_command"
require_relative "commands/plans_command"
require_relative "commands/plan_command"

require_relative "ui/help_renderer"
require_relative "help_topics"

# Thin dispatcher: checks if input starts with "/", extracts the first word,
# looks up the command class in a registry map, and delegates.
class CommandHandler
  include Reporting

  attr_reader :file_list,
    :ui,
    :settings,
    :logger

  # Registry: command name (without slash) -> class
  COMMANDS = {
    "about"         => Commands::AboutCommand,
    "grant"         => Commands::GrantCommand,
    "clear"         => Commands::ClearCommand,
    "dialog"        => Commands::DialogCommand,
    "retry"         => Commands::RetryCommand,
    "session"       => Commands::SessionCommand,
    "session-clear" => Commands::SessionClearCommand,
    "compact"       => Commands::CompactCommand,
    "ctx"           => Commands::CtxCommand,
    "jobs"          => Commands::JobsCommand,
    "save"          => Commands::SaveCommand,
    "reasoning"     => Commands::ReasoningCommand,
    "replay"        => Commands::ReplayCommand,
    "sessions"      => Commands::SessionsCommand,
    "tools"         => Commands::ToolsCommand,
    "tag"           => Commands::TagCommand,
    "mcp"           => Commands::McpCommand,
    "models"        => Commands::ModelsCommand,
    "model"         => Commands::ModelCommand,
    "param"         => Commands::ParamCommand,
    "help"          => Commands::HelpCommand,
    "exit"          => Commands::ExitCommand,
    "yolo"          => Commands::YoloCommand,
    "palette"       => Commands::PaletteCommand,
    "stream"        => Commands::StreamCommand,
    "skills"        => Commands::SkillsCommand,
    "markdown"      => Commands::MarkdownCommand,
    "memory"        => Commands::MemoryCommand,
    "plans"         => Commands::PlansCommand,
    "plan"          => Commands::PlanCommand,
  }.freeze

  def initialize(
    file_list:,
    ui:,
    settings:,
    registry:,
    system_saver:,
    turn_engine_factory:,
    locator:,
    logger:
  )
    @file_list = file_list
    # The run-wide posture/consent state (#286): posture commands read and
    # write it directly instead of routing through TurnEngine.
    @settings  = settings
    @exiting   = false
    @ui        = ui
    @logger = logger

    # One renderer for the whole run: it reads the registry this class owns,
    # so /help can never list a different set than /dispatch accepts.
    @help_renderer = UI::HelpRenderer.new(
      registry: COMMANDS,
      ui:,
      settings: @settings)
    HelpTopics.validate!(COMMANDS.keys)
    # The JobRegistry the run owns (#286), exposed through Reporting#registry;
    # it is passed to every command built here (build_command).
    self.registry = registry
    # The run's single SystemSaver (#548), passed to every command built here.
    self.system_saver = system_saver
    # The run's TurnEngineFactory and SessionLocator (#548), passed to every
    # command built here, like the registry.
    @turn_engine_factory = turn_engine_factory
    @locator = locator
  end

  # The run's single MainLoop (issue #286 increment 3). The loop builds itself and
  # hands the handler a reference so a command that drives an LLM round (a direct
  # prompt, /retry, /compact) submits to the loop's worker instead of starting a
  # drain loop of its own. Set by the CLI right after the loop is built.
  attr_accessor :main_loop

  def exiting?
    # The harness.restart tool's request (issue #695) ends the run exactly
    # like /exit does - the loop breaks on exiting?, the normal save path
    # runs, and CLI#run maps the still-set flag to the relaunch status.
    return true if @settings.relaunch_requested?

    @exiting
  end

  # The dispatcher reaches the TurnEngine through the foreground job the run's
  # registry marks (its #run_prompt), never a global (#286).
  def foreground_turn_engine
    registry.foreground_job&.turn_engine
  end

  # Classify and route ONE submitted line (issue #661): the single
  # decide-what-a-line-is point the idle loop (#handle) and the live note read
  # (MainLoop#read_pending_note?) both call, so a "!cmd" can never classify as a
  # bang on one path and free text on the other (issue #647). A "!" runs a shell
  # command locally (issue #129); a "/command" goes through the registry. Both
  # are CONSUMED here and return nil. A bare line returns :text: this dispatcher
  # never owns it - only the caller knows whether a turn is live, so the caller
  # decides whether bare text becomes an idle :submit turn or a live steering
  # note. #live is whether a turn is running: it gates a slash command that
  # would otherwise start a second drain loop over the single queue.
  def dispatch(input, live:)
    case InputKind.of(input)
    when :bang
      run_bang_command(input.to_s.strip[1..].to_s.strip)
      nil
    when :slash
      dispatch_slash(input, live:)
      nil
    else
      :text
    end
  end

  # The slash half of #dispatch, shared by the idle and live paths (issue #661):
  # one registry lookup and one unknown-command message, instead of the two
  # copies the idle #handle and the old #run_mid_turn carried. A command that
  # needs an LLM round or rebuilds the run is refused while a turn is live
  # (#live) with a hint instead of silently starting a second drain loop - the
  # poll loop IS the main thread.
  def dispatch_slash(input, live:)
    # Flatten multiline slash commands into one line.
    name, args = input.to_s.gsub(/\s*\n\s*/, " ")[1..].split(" ", 2)
    args ||= ""
    cmd_class = COMMANDS[name]
    if cmd_class.nil?
      unknown_command(name)
      return
    end

    if live && !cmd_class.mid_turn_safe?
      emit_role(
        :kind,
        "/#{name} is not available while a turn is running",
        origin: "note")
      return
    end

    cmd = build_command(cmd_class)
    cmd.handle(args)
    @exiting = true if cmd.respond_to?(:exited?) && cmd.exited?
  end

  # An idle submit (issue #286 increment 4c): the run loop hands EVERY idle
  # line here. #dispatch consumes a "!cmd" and a "/command"; a bare prompt is
  # recorded and submitted to the worker as a :submit event, and the return
  # value is the JOB whose :done the loop must drain (a command consumes the
  # line and returns nil, so the loop reads live-ness back off the JOB - no
  # submit can be posted without a drainer). No command blocks the main thread
  # on a turn.
  def handle(input)
    input = input.strip
    return if input.empty?
    return unless dispatch(input, live: false) == :text

    # A bare prompt is a submit: record the user's line, then post it. The
    # worker decides what it becomes from its own state.
    registry.record_user_prompt(input)
    submit_turn(
      kind: :submit, job_id: registry.foreground_job.id, payload: input)
  end

  # Post one QueuedEvent to the run loop's worker EventQueue and return the
  # job the loop must drain. The non-blocking shape the event model demands:
  # the handler never waits for the turn - MainLoop#run's drain state renders
  # it.
  def submit_turn(kind:, job_id:, payload: nil, block: nil)
    @main_loop&.begin_turn(
      QueuedEvent.build(kind:, job_id:, payload:, block:))
  end

  # Build a command instance with the run's context. Shared by the idle and live
  # slash paths (#dispatch_slash) so both construct identically.
  def build_command(cmd_class)
    cmd_class.new(
      file_list:,
      ui:,
      help_renderer: @help_renderer,
      settings: @settings,
      registry:,
      system_saver:,
      turn_engine_factory: @turn_engine_factory,
      main_loop: @main_loop,
      locator: @locator)
  end

  # issue #129: `! cmd` runs a shell command locally, bypassing the model.
  # The same safety model as the shell.run tool applies (CommandRunner):
  # the full command is shown and an explicit "Allow" is required unless the
  # prefix is in the local shell allowlist (shell_commands.yml - separate
  # from the shell.run list). The command and its output never enter the
  # session. Runs on the main thread - the dialog is served in place on the
  # console, no worker involved.
  def run_bang_command(command)
    if command.empty?
      ui.puts "  usage: ! <command> (runs locally, never sent to the model)"
      return
    end

    # Flatten multiline input the same way slash commands are flattened.
    command = command.gsub(/\s*\n\s*/, " ").strip

    # Issue #221: the bang path is the one place where the harness asks a
    # human to confirm a command the SAME human just typed - the purest form
    # of consent fatigue. The config key 'bang_requires_confirmation'
    # (default true, i.e. today's behavior) lets the user drop it: with the
    # key false, auto_approve_all is passed to the runner and every bang
    # command runs immediately. YOLO does NOT cover bang syntax - the
    # human's own typing is already the consent, so a separate switch
    # controls it (the user's choice for issue #221). Either way the
    # disaster denylist still gates the command: `! rm -rf /` is always
    # confirmed.
    runner = CommandRunner.new(
      @file_list,
      @settings,
      label: "shell",
      # failed commands traced in context.log (issue #185)
      turn_engine: foreground_turn_engine,
      title_fmt: CommandRunner::BANG_TITLE,
      ui: @ui,
      list: :shell,
      # Default true: bang commands keep the confirmation dialog (issue #221).
      auto_approve_all: @settings.bang_requires_confirmation == false,
      logger:)

    result = runner.run(command).to_s

    if result.start_with?("error: user denied")
      # The runner already printed the denial status line.
    elsif result.start_with?("error:")
      # State the :error role; UI::Renderer adds the label (#146 / #466),
      # and the sink decides its color. No hand-written "  [error] " prefix.
      emit_role(:error, result.delete_prefix("error: "))
    else
      ui.puts result
    end
  end

  # A turn ended with a task error: report it the way the old run_on_task did -
  # the painted :error role - the same alert hue as a bang-runner error, the
  # owner's #469 call - plus the aborted-turn summary (printed, not emitted:
  # the turn is over, an event would be read by the next one, #567).
  def report_turn_error(job, error)
    emit_role(:error, error) if error
    summary = job.turn_engine&.aborted_turn_stats_line(job.id)
    return if summary.nil?

    # The summary is note DATA, so it goes through the renderer like every other
    # role line rather than being printed as a pre-formatted string.
    emit_role(:stats, summary, origin: "turn")
  end

  private

  # A wrong command name is usually a typo, so name the closest registered
  # names - all of them derived from the SAME registry the dispatch just
  # missed (issue #323).
  def unknown_command(name)
    suggestions = @help_renderer.command_suggestions(name)
    if suggestions.empty?
      ui.puts "Unknown command: /#{name}. Type /help for available commands."
      return
    end

    named = suggestions.map { |s| "/#{s}" }.join(", ")
    ui.puts "Unknown command: /#{name}. Did you mean #{named}? (/help lists all)"
  end
end
