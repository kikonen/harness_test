# frozen_string_literal: true

require_relative "ui"
require_relative "command_help"
require_relative "queued_event"
require_relative "reporting"
require_relative "ui/help_renderer"

# Shared base for the slash-command classes in lib/commands/.
#
# Commands take an explicit `ui:` object (UI::Console) so that no command
# code references $stdout/$stdin directly. A TUI can later swap the
# underlying stream for a panel/draw sink without touching any command.
#
# Includes Reporting (issue #235): a command that drives an LLM round
# (/retry issue #235, /compact issue #253) hands it to the run loop's worker via
# #submit_turn, the same route a bare prompt takes, and prints through
# #emit_line so its lines stay on the event queue.
class Command
  include Reporting

  attr_reader :settings, :file_list, :ui, :help_renderer
  # The run's MainLoop itself - for the commands that act on the loop's own
  # state (a dialog mode's redraw). Most commands reach the loop
  # through #submit_turn and never read this.
  attr_reader :main_loop

  # Every command class declares its own HELP (a CommandHelp). /help renders it
  # from the dispatch registry, so a command that has no help entry fails loudly
  # the first time help is asked for instead of being silently missing from the
  # listing (issue #323).
  def self.help
    return const_get(:HELP) if const_defined?(:HELP, false)

    raise TurnEngineError, "#{name} declares no HELP (see CommandHelp)"
  end

  # Whether this command may run WHILE a turn is running (a mid-turn submit
  # dispatched on the main thread). Default true: edit mode allows all commands
  # (doc/unified_loop_design.md). A command opts OUT when it cannot run safely
  # while a turn is live: one that drives an LLM round (#submit_turn) would hand
  # a second turn to the same worker the live turn owns - refused until it
  # becomes a block-kind event to the live worker - and one that rebuilds or ends
  # the whole run (exit) has no live loop to act in.
  def self.mid_turn_safe?
    true
  end

  def initialize(
    file_list: nil,
    ui:,
    help_renderer: nil,
    settings: nil,
    registry: nil,
    system_saver: nil,
    turn_engine_factory: nil,
    main_loop: nil,
    locator: nil
  )
    @file_list  = file_list
    @ui         = ui
    # Only /help renders it; every other command ignores it.
    @help_renderer = help_renderer
    # The run-wide config + posture/consent state (#286). Commands read the
    # resolved config through settings' named accessors (or []), never a raw
    # options bag. A posture command reads and writes it directly here.
    @settings = settings
    # The JobRegistry the run owns (#286): Reporting records main-thread reports
    # into it.
    self.registry = registry
    self.system_saver = system_saver
    # The run's single MainLoop (#286): #submit_turn posts a QueuedEvent to the
    # loop's worker. A command that never runs a turn ignores it.
    @main_loop = main_loop
    # The run's TurnEngineFactory and SessionLocator (#548): a command that adds
    # an agent builds through the factory; a command that names where a session
    # lives reads the locator. The dispatcher hands both to every command it
    # builds; CLI's terminal-mode SessionsCommand is handed the locator and no
    # factory.
    @turn_engine_factory = turn_engine_factory
    @locator = locator
  end

  # issue #286 increment 4c: post this command's LLM round to the run loop's
  # worker as a QueuedEvent. The loop drains it by reading the JOB's status, so
  # this returns nothing a caller could misuse: a round that is posted is a round
  # the loop will drain.
  # A bare prompt is a :submit event; a command's own round is a block-kind
  # event the worker runs as a mini-turn. Non-blocking: a command
  # never waits on a turn - MainLoop#run's drain state renders it. Legal only
  # from the idle state; a command that runs mid-turn is refused
  # (mid_turn_safe?) or sends a block-kind event instead.
  def submit_turn(kind:, job_id:, payload: nil, block: nil)
    @main_loop&.begin_turn(
      QueuedEvent.build(kind:, job_id:, payload:, block:))
  end

  # True while the run loop is draining a live turn on the worker.
  def turn_live?
    job = @main_loop&.shown_job
    !job.nil? && job.running?
  end

  # Send a block-kind event (:compact / :retry) to the live turn this command
  # is being dispatched in (#286 increment 4): fire-and-forget, the turn keeps
  # running and the job's own thread runs the block as a mini-turn at its next
  # request boundary.
  def send_block_event(kind:, block:)
    @main_loop&.request_event(kind:, block:)
  end

  # A command reaches the TurnEngine through the FOREGROUND job it acts on (#286),
  # never a global: a TurnEngine lives INSIDE a Job, so this reads the one on the
  # job the run's registry marks foreground. The `&.` covers a registry with no
  # foreground job; a job with no engine answers nil from #turn_engine on its own.
  # Named for the job it reads off, so a later background/sub-agent engine reads
  # the same way.
  def foreground_turn_engine
    registry.foreground_job&.turn_engine
  end

  # Print this command's usage on a bad argument (issue #471) from its own HELP
  # (usage + forms + form_notes), NOT a hand-aligned block. Replaces each
  # command's old private #usage. Falls back to a registry-less UI::HelpRenderer when
  # none was injected (a command built in a spec): render_inline is registry-
  # independent, so it still emits the same lines.
  def render_usage
    renderer = @help_renderer || UI::HelpRenderer.new(registry: {})
    renderer.render_inline(self.class.help).each { |line| @ui.puts line }
  end
end
