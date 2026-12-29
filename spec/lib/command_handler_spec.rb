# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'command_handler'
require 'command_runner'
require 'system_settings'
require 'job_registry'
require 'turn_engine_factory'
require 'session_locator'
require 'system_saver'

RSpec.describe CommandHandler do
  # A main job carrying an engine light enough for the bang path (which only
  # asks the engine for its logger to trace failed commands). #286: the run
  # always owns a registry with a main job, so the host must too - a command
  # handler with no registry is not a state the app can reach.
  # The double answers the WHOLE interface the bang CommandRunner reads off the
  # engine (logger, auto-approve posture, tool payload, spinner suffix, chain,
  # client), so the runner reads each straight through instead of asking
  # respond_to?.
  def bang_turn_engine
    Class.new do
      def logger = nil
      def command_safety_auto_approve_effective? = false
      def tools_payload = nil
      def tool_wait_suffix = nil
      def session = nil
      def client = nil
    end.new
  end

  def bang_registry
    JobRegistry.new(logger: Logger.new(File::NULL)).tap { |r| r.add_job(kind: :main, turn_engine: bang_turn_engine) }
  end

  # The dispatcher's run collaborators: CLI#setup builds a locator, a
  # SystemSaver and a TurnEngineFactory, wires the factory into the registry as
  # the run's job factory, and only then builds the handler. This mirrors that
  # order with the real objects - a handler without them is a state the app
  # cannot reach, and each is inert until a command acts on it.
  def handler_for(dir, console, settings, registry)
    locator = SessionLocator.new(dir)
    system_saver = SystemSaver.new(locator, registry, settings:,
                                   logger: Logger.new(File::NULL))
    file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
    turn_engine_factory = TurnEngineFactory.new(registry:, locator:, settings:,
                                         file_list:, system_saver:,
                                         logger: Logger.new(File::NULL))
    registry.job_factory = turn_engine_factory
    described_class.new(
      logger: Logger.new(File::NULL),
      file_list:,
      settings:,
      ui: console,
      registry:,
      system_saver:,
      turn_engine_factory:,
      locator:)
  end

  def make_handler(dir, console, options: {})
    handler_for(dir, console, SystemSettings.from_options(options), bang_registry)
  end

  def drive_bang(dir, *dialog_lines)
    stdin  = StringIO.new(dialog_lines.join("\n"))
    stdout = StringIO.new
    console = UI::Console.new(stdout: stdout, stdin: stdin,
                              palette: UI::Palette.fetch('none'))
    [make_handler(dir, console), stdout]
  end

  # issue #695: the harness.restart tool's request ends the run through the
  # SAME exiting? the /exit dispatch feeds - the loop code never learns about
  # the relaunch, it just sees an exit request.
  describe '#exiting? and the relaunch request (issue #695)' do
    it 'is false while nothing asked' do
      Dir.mktmpdir do |dir|
        handler, = drive_bang(dir)
        expect(handler.exiting?).to be false
      end
    end

    it 'is true once the run-wide relaunch flag is set (no /exit typed)' do
      Dir.mktmpdir do |dir|
        handler, = drive_bang(dir)
        handler.instance_variable_get(:@settings).request_relaunch!('harness.restart')
        expect(handler.exiting?).to be true
      end
    end
  end

  # issue #469: the turn's failure line is the painted :error role - the same
  # alert hue as the bang-runner error - and the label is the renderer's, not
  # baked into the emitted string.
  describe '#report_turn_error role line (issue #469)' do
    # A job with no agent: the summary is read off the job's engine, and one
    # that never got one has no chain to summarise.
    def agentless_job
      JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :main)
    end

    it 'states the failure with the renderer-added error label' do
      Dir.mktmpdir do |dir|
        console = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new,
                                  palette: UI::Palette.fetch('none'))
        handler = make_handler(dir, console)

        handler.report_turn_error(agentless_job, 'RuntimeError: boom')

        expect(console.stdout.string).to include('error: RuntimeError: boom')
      end
    end

    it 'paints the line with the :error role (the deliberate alert hue)' do
      Dir.mktmpdir do |dir|
        stdout  = StringIO.new
        console = UI::Console.new(stdout: stdout, stdin: StringIO.new,
                                  palette: UI::Palette.fetch('default'))
        handler = make_handler(dir, console)

        handler.report_turn_error(agentless_job, 'boom')

        expect(stdout.string).to include("\e[")
        expect(stdout.string.gsub(/\e\[[0-9;]*m/, "")).to include('error: boom')
      end
    end
  end

  describe '#handle bang syntax (issue #129)' do
    it 'runs an allowed command and prints the result to the console' do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, '.harness'))
        File.write(File.join(dir, '.harness', 'shell_commands.yml'),
                   YAML.dump(['echo']))

        handler, stdout = drive_bang(dir)
        handler.handle('! echo bang')

        expect(stdout.string).to include('exit code: 0')
        expect(stdout.string).to include('bang')
      end
    end

    it 'does NOT auto-approve from the shell.run tool list' do
      Dir.mktmpdir do |dir|
        # A grant saved by the MODEL tool must not auto-approve a
        # locally typed command (issue #129).
        FileUtils.mkdir_p(File.join(dir, '.harness'))
        File.write(File.join(dir, '.harness', 'allowed_commands.yml'),
                   YAML.dump(['echo']))

        handler, stdout = drive_bang(dir, '4') # would cancel the dialog
        handler.handle('! echo bang')

        expect(stdout.string).to include('Run shell command:')
        expect(stdout.string).to include('[shell] ✗ denied by user')
      end
    end

    it 'serves the approval dialog in place for unapproved commands' do
      Dir.mktmpdir do |dir|
        handler, stdout = drive_bang(dir, '1') # Allow(1)
        handler.handle('! echo bang')

        expect(stdout.string).to include('Run shell command:')
        expect(stdout.string).not_to include('The model is requesting')
        expect(stdout.string).to include('exit code: 0')
        expect(stdout.string).to include('bang')
      end
    end

    it 'does not run when the user cancels' do
      Dir.mktmpdir do |dir|
        handler, stdout = drive_bang(dir, '4') # Allow(1), grants(2,3), Cancel(4)
        handler.handle('! echo bang')

        expect(stdout.string).not_to include('exit code:')
        expect(stdout.string).to include('[shell] ✗ denied by user')
      end
    end

    it 'shows a usage hint for a bare "!"' do
      Dir.mktmpdir do |dir|
        handler, stdout = drive_bang(dir)
        handler.handle('!')

        expect(stdout.string).to include('usage: ! <command>')
      end
    end

    it 'reports runner errors with an error prefix' do
      Dir.mktmpdir do |dir|
        allow_any_instance_of(CommandRunner).to receive(:run)
                .and_return("error: directory 'missing' does not exist")
        handler, stdout = drive_bang(dir)
        handler.handle('! echo hi')

        # #466: the role is emitted, the renderer adds the label (not a
        # hand-written "  [error] " prefix baked into the content).
        expect(stdout.string)
          .to include("error: directory 'missing' does not exist")
      end
    end

    it 'flattens multiline bang input before executing' do
      Dir.mktmpdir do |dir|
        allow_any_instance_of(CommandRunner).to receive(:run)
                .with('echo a b') { 'exit code: 0 (0.0s)' }
        handler, stdout = drive_bang(dir)
        handler.handle("! echo a\nb")

        expect(stdout.string).to include('exit code: 0')
      end
    end

    # #286 increment 4c: a bare prompt is no longer rejected here - the run
    # loop hands EVERY idle submit to #handle, which records the line and
    # submits the round through the loop, returning the job to drain.
    it 'submits a plain-text prompt as a turn, and "!" lines run the shell' do
      Dir.mktmpdir do |dir|
        stdout = StringIO.new
        handler = make_handler(dir, UI::Console.new(stdout: stdout))
        handler.main_loop = Object.new.tap do |loop_|
          loop_.define_singleton_method(:begin_turn) { |_event| :job }
        end

        allow(handler).to receive(:run_bang_command) { |_c| :shelled }

        expect(handler.handle('hello there')).to eq(:job)

        handler.handle('! ls -la')
        expect(handler).to have_received(:run_bang_command).with('ls -la')
      end
    end

    # issue #221: the bang consent switch. bang_requires_confirmation is
    # the DEFAULT (today's dialog behavior); only an explicit false drops
    # it, and it reaches the runner as auto_approve_all. YOLO is NOT
    # consulted here - the bang path has its own key (the user's own
    # typing is already the consent).
    describe 'bang confirmation option (issue #221)' do
      def handler_with_options(dir, options)
        handler = make_handler(dir, UI::Console.new(stdout: StringIO.new))
        handler.instance_variable_set(:@settings, SystemSettings.from_options(options))
        handler
      end

      def captured_auto_approve(handler, line)
        captured = nil
        allow(CommandRunner).to receive(:new).and_wrap_original do |m, *args, **kwargs|
          captured = kwargs[:auto_approve_all]
          m.call(*args, **kwargs)
        end
        allow_any_instance_of(CommandRunner).to receive(:run)
                .and_return('exit code: 0 (0.0s)')
        handler.handle(line)
        captured
      end

      it 'passes auto_approve_all: false by default (keep the dialog)' do
        Dir.mktmpdir do |dir|
          handler = handler_with_options(dir, {}) # key absent -> dialog kept
          expect(captured_auto_approve(handler, '! echo x')).to be(false)
        end
      end

      it 'passes auto_approve_all: true only when bang confirmation is turned off' do
        Dir.mktmpdir do |dir|
          handler = handler_with_options(dir, { bang_requires_confirmation: false })
          expect(captured_auto_approve(handler, '! echo x')).to be(true)
        end
      end
    end
  end

  # issue #323: an unregistered name gets its suggestion from the SAME registry
  # the dispatch just missed (the old message only said "type /help").
  describe '#handle unknown command (issue #323)' do
    def drive_command(dir, line)
      stdout = StringIO.new
      handler = make_handler(dir, UI::Console.new(stdout: stdout, stdin: StringIO.new('')))
      handler.handle(line)
      stdout.string
    end

    it 'suggests the closest registered command for a typo' do
      Dir.mktmpdir do |dir|
        out = drive_command(dir, '/garnt')

        expect(out).to include('Unknown command: /garnt')
        expect(out).to include('Did you mean /grant?')
      end
    end

    it 'falls back to pointing at /help when nothing is close' do
      Dir.mktmpdir do |dir|
        out = drive_command(dir, '/xyzzy')

        expect(out).to include('Unknown command: /xyzzy')
        expect(out).not_to include('Did you mean')
        expect(out).to include('/help')
      end
    end
  end

  describe '#dispatch with live: true (issue #286 mid-turn command dispatch)' do
    # An engine double light enough for a read-only safe command (/ctx): it
    # answers no conversation, so /ctx reports and renders without an LLM.
    # The /jobs list reads each job's chain pending state (issue #742) and its
    # AgentStats cells; this double carries no model source, so those read "".
    def ctx_turn_engine
      Class.new do
        def context_usage = nil
        def markdown_max_width = nil
        def model_config = nil
        def session_manager = nil
        def session = Class.new do
          def pending? = false
          def context_used = nil
        end.new
      end.new
    end

    def mid_handler(stdout)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main, turn_engine: ctx_turn_engine)
      handler_for(Dir.pwd, UI::Console.new(stdout: stdout, stdin: StringIO.new('')),
                  SystemSettings.from_options({}), registry)
    end

    # A bare line is NOT owned by the dispatcher (#661): it returns :text so the
    # caller routes it (a live worker takes it as a steering note), and prints
    # nothing itself.
    it 'returns :text for a bare submit and prints nothing' do
      stdout = StringIO.new
      expect(mid_handler(stdout).dispatch('please steer left', live: true)).to eq(:text)

      expect(stdout.string).to be_empty
    end

    # #661: ONE dispatcher classifies both read paths, so a "!cmd" submitted
    # while a turn is live reaches the bang path too (the old run_mid_turn only
    # accepted "/"), and the line is consumed - the live worker never sees it.
    it 'routes a live bang submit to the bang path' do
      stdout = StringIO.new
      handler = mid_handler(stdout)
      allow(handler).to receive(:run_bang_command)

      expect(handler.dispatch('! echo hi', live: true)).to be_nil

      expect(handler).to have_received(:run_bang_command).with('echo hi')
    end

    it 'runs a safe command inline on the main thread' do
      stdout = StringIO.new
      mid_handler(stdout).dispatch('/ctx', live: true)

      expect(stdout.string).to include('No conversation yet')
    end

    it 'refuses a command that would start a nested drain loop' do
      stdout = StringIO.new
      mid_handler(stdout).dispatch('/retry', live: true)

      expect(stdout.string).to include('/retry is not available while a turn is running')
    end

    it 'dispatches /jobs mid-turn (the list reaches the registry, not a refusal)' do
      stdout = StringIO.new
      mid_handler(stdout).dispatch('/jobs', live: true)

      expect(stdout.string).to include('Jobs - live (foreground marked *)')
    end

    it 'refuses a run-ending command (exit) while a turn runs' do
      stdout = StringIO.new
      mid_handler(stdout).dispatch('/exit', live: true)

      expect(stdout.string).to include('/exit is not available while a turn is running')
    end

    it 'names an unknown slash command like the idle path' do
      stdout = StringIO.new
      mid_handler(stdout).dispatch('/xyzzy', live: true)

      expect(stdout.string).to include('Unknown command: /xyzzy')
    end
  end

  # #548: the factory and the locator belong to the run owner, and a command
  # that adds an agent builds through them, so build_command must hand both down
  # the way it hands the registry.
  describe 'the factory and locator passed to built commands (issue #548)' do
    it 'gives a built command the run turn_engine_factory and locator' do
      seen   = {}
      probe  = Class.new(Commands::JobsCommand) do
        def handle(_args)
          @seen[:factory] = @turn_engine_factory
          @seen[:locator] = @locator
        end
      end
      handler = make_handler(Dir.mktmpdir, UI::Console.new(stdout: StringIO.new))

      handler.send(:build_command, probe).tap { |c| c.instance_variable_set(:@seen, seen) }.handle('')

      expect(seen[:factory]).to be(handler.instance_variable_get(:@turn_engine_factory))
      expect(seen[:locator]).to be(handler.instance_variable_get(:@locator))
    end
  end
end
