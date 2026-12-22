# frozen_string_literal: true

require 'logger'
require 'main_loop'
require 'worker'
require 'harness'
require 'input_path'
require 'job_registry'
require 'ui/spinner'
require 'system_settings'
require 'stringio'

# The MainLoop is the run's ONE main loop (issue #286 increment 3): the idle
# prompt read and a turn's event drain are two modes of it. These specs drive
# those methods the way the loop calls them: the instance methods through a
# MainLoop built around a live worker, the posture-badge helper as a class
# method.
# The loop's system-half writer (#725): MainLoop#post_save_beat calls it on every
# save beat. Most specs only need something that takes the call; the beat's own
# specs pass one in and read #calls.
class LoopBeatSaver
  attr_reader :calls

  def initialize
    @calls = 0
  end

  def save_system_half
    @calls += 1
  end
end

RSpec.describe MainLoop do

  let(:logger) { Logger.new(File::NULL) }
  # The loop holds no worker (#286): it acts on the shown job's own worker, so
  # these specs build the smallest real registry (a single main job) and the
  # loop builds the worker lazily. The commands double answers what the loop
  # dispatches.
  def spec_loop(input_path: nil, ui: nil, system_saver: LoopBeatSaver.new, **kwargs)
    registry = JobRegistry.new(logger:)
    registry.add_job(kind: :main)
    ui ||= UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
    commands = kwargs.delete(:commands) { Object.new }
    MainLoop.new(system_saver:, registry:, ui:, commands:,
                        input_path: input_path || InputPath.new(ui:, logger:), **kwargs, logger:)
  end

  # A loop over a registry whose foreground job ALREADY has a live worker
  # (the CLI's shape): the loop acts on that worker instead of building one.
  def worker_loop(ui:, system_saver: LoopBeatSaver.new, registry: nil,
                  job: nil, input_path: nil, commands: Object.new)
    registry ||= JobRegistry.new(logger:)
    job ||= registry.add_job(kind: :main)
    worker = registry.worker_for(job)
    # A worker is LIVE while its thread runs (idle included), and a request is
    # only outstanding while a live worker owes an answer - so the helper's
    # worker has to actually be started, the way registry#worker_for starts it.
    worker.start unless worker.alive?
    [MainLoop.new(system_saver:, registry:, ui:, commands:,
                         input_path: input_path || InputPath.new(ui:, logger:), logger:), worker]
  end

  # The dialog specs: a loop over a main job plus one BACKGROUND job, the shown
  # job idle with no worker, so a background request is NOT over a live turn
  # and escalates at once. The commands stand-in answers dispatch like the real
  # dispatcher does for a bare line: the loop routes a "/command" or "!cmd"
  # typed in the dialog mode through it.
  def dialog_loop
    registry = JobRegistry.new(logger:)
    main = registry.add_job(kind: :main)
    background = registry.add_job(kind: :command, requested_by: main)
    ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
    commands = Object.new
    def commands.dispatch(_text, **) = :text
    loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:,
                                input_path: InputPath.new(ui:, logger:), logger:)
    [loop_, background]
  end

  # The same loop on a host that can PEEK its stdin (a raw-held tty): the dialog
  # mode then waits for a keypress before entering the editor, which is the state
  # an explicit /dialog has to break out of (#753's follow-up).
  def peek_gated_dialog_loop
    loop_, background = dialog_loop
    allow(loop_).to receive(:idle_read_peek_gated?).and_return(true)
    allow(loop_.input_path).to receive(:pending?).and_return(false)
    [loop_, background]
  end

  # A dialog whose console I/O is canned, so the spec never reads a real stdin.
  def dialog_double(answer)
    d = Object.new
    d.define_singleton_method(:grant?) { false }
    d.define_singleton_method(:title) { 'Pick one' }
    d.define_singleton_method(:perform_direct) { |_ui| answer }
    d.define_singleton_method(:render_header) { |_ui| nil }
    d.define_singleton_method(:resolve_choice) { |_res, _ui| [true, answer] }
    d
  end

  # The dialog mode reads through the run's ONE input path: the stub answers
  # the given results in order (default: one submitted choice line).
  def stub_dialog_input(loop_, *results)
    results = [UI::Editor::EDITOR_RESULT.new('1', :submitted)] if results.empty?
    allow(loop_.input_path).to receive(:read) { results.shift }
  end

  # The loop's dialog state is ONE priority queue whose head is the dialog being
  # served (#778). The specs read it through these two, so nothing can pin a
  # second "active" variable that might disagree with the queue.
  def dialog_queue(loop_)
    loop_.instance_variable_get(:@dialogs)
  end

  def served_dialog(loop_)
    dialog_queue(loop_).first
  end

  describe 'spinner head memory (issue #286)' do
    # The order is the point (issue #286): the data lands in the HEAD first,
    # and the spinner content is built FROM the head cell - not from the raw
    # event. Storing is the registry's act (into the buffer of the job the event
    # NAMED); rendering is the loop's, and it reads the head the registry stored.
    # A recording stand-in spinner proves the value it receives is the head
    # cell's content, so the head is the single source of live state.
    it 'the registry stores the head and render_event builds the spinner from it' do
      loop_ = spec_loop
      seen = []
      recorder = Class.new do
        define_method(:update_detail) { |message:, suffix:| seen << [message, suffix] }
        define_method(:running?) { true }
      end.new
      loop_.spinner = recorder

      event = { type: :spinner_detail, origin: :session_manager, job: 0,
                content: { message: 'Sending', suffix: 'ctx 12%' } }
      loop_.registry.record(event)
      loop_.render_event(event)

      expect(loop_.shown_job.buffer.cell(:session_manager, :spinner_detail).content)
        .to eq(message: 'Sending', suffix: 'ctx 12%')
      expect(seen).to eq([['Sending', 'ctx 12%']])
    end
  end

  # The loop's renderer is resolved PER RENDER (issue #286): the markdown
  # posture is the run settings' live value, so /markdown reaches the NEXT
  # answer - and a markdown-off run stays byte-for-byte raw.
  describe 'the loop renders with the live markdown posture (issue #106)' do
    def render_response(markdown)
      settings = SystemSettings.from_options({ markdown: markdown })
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      loop_ = spec_loop(ui: ui, settings: settings)
      event = { type: :response, origin: :task, job: 0,
                content: 'Some **bold** text.' }
      loop_.registry.record(event)
      loop_.render_event(event)
      ui.stdout.string
    end

    it 'an opted-in :response answer is rendered as markdown' do
      out = render_response(true)

      expect(out).to include("\e[1mbold\e[0m")
      expect(out).not_to include('**')
    end

    it 'a markdown-off answer stays verbatim' do
      expect(render_response(false)).to include('Some **bold** text.')
    end
  end

  # issue #784: the loop's renderer carries the reasoning posture, so a capped
  # run draws a capped plan: entry on the console - and a cap of 0 prints
  # nothing at all (the entry is still stored in the job's buffer).
  describe 'the loop renders with the live reasoning posture (issue #784)' do
    def render_plan(settings)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      loop_ = spec_loop(ui: ui, settings: settings)
      event = { type: :plan, origin: :task, job: 0,
                content: (1..12).map { |i| "thinking line #{i}" }.join("\n") }
      loop_.registry.record(event)
      loop_.render_event(event)
      ui.stdout.string
    end

    it 'caps the entry at the configured count' do
      out = render_plan(SystemSettings.from_options({ reasoning_lines: 4 }))

      expect(out.lines.size).to eq(4)
      expect(out).to include('reasoning lines omitted')
      expect(out).not_to include('thinking line 7')
    end

    it 'prints nothing at a cap of 0' do
      expect(render_plan(SystemSettings.from_options({ reasoning_lines: 0 }))).to eq('')
    end

    it 'draws the entry in full with no cap (the default)' do
      expect(render_plan(SystemSettings.from_options({})).lines.size).to eq(12)
    end
  end

  # issue #224 follow-up: the spinner badge ALWAYS shows the command
  # consent mode (live, re-read every frame) when the harness exposes it.
  describe 'MainLoop#ensure_spinner_running mode badge (issue #224 follow-up)' do
    def mode_harness(label)
      # #286: the consent/stream labels live under harness#settings; the plan
      # label is Harness-owned. A stand-in settings answers the posture labels.
      settings = Object.new
      settings.define_singleton_method(:command_mode_label) { label }
      settings.define_singleton_method(:stream_mode_label) { nil }
      h = Object.new
      h.define_singleton_method(:settings) { settings }
      h.define_singleton_method(:plan_mode_label) { nil }
      h
    end

    def loop_with_harness(harness)
      loop_ = spec_loop
      loop_.worker.harness = harness
      loop_
    end

    it 'installs a live badge callable when the harness has a mode label' do
      loop_with_harness(mode_harness('AUTO-APPROVE')).ensure_spinner_running

      expect(loop_with_harness(nil).worker).not_to be_nil
      loop_ = loop_with_harness(mode_harness('AUTO-APPROVE'))
      loop_.ensure_spinner_running
      expect(loop_.visible_spinner.badge).to respond_to(:call)
      expect(loop_.visible_spinner.badge.call).to eq('[job 0 main] [AUTO-APPROVE]')
    end

    it 'installs no badge when there is no harness at all (unit-test harness)' do
      loop_ = loop_with_harness(nil) # the job half of the badge needs no harness
      loop_.ensure_spinner_running

      # The job half exists on its own: a badge names which job is working even
      # with no harness and no posture tag.
      expect(loop_.visible_spinner.badge.call).to eq('[job 0 main]')
    end

    # #548: the spinner line must say WHICH job is working once a run has more
    # than one agent. The badge carries it ahead of the posture tags.
    describe 'the job half of the badge (issue #548)' do
      def job_loop(kind, harness: nil)
        registry = JobRegistry.new(logger:)
        registry.add_job(kind: kind)
        ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
        loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands: Object.new,
                                    input_path: InputPath.new(ui:, logger:), logger:)
        loop_.worker.harness = harness
        loop_
      end

      it 'names a non-main job the turn belongs to' do
        loop_ = job_loop(:sub_agent)
        loop_.ensure_spinner_running
        expect(loop_.visible_spinner.badge.call).to eq('[job 0 sub_agent]')
      end

      it 'names the job and the posture on the same badge' do
        loop_ = job_loop(:command, harness: mode_harness('YOLO'))
        expect(described_class.turn_badge(job: loop_.shown_job, harness: loop_.worker.harness))
          .to eq('[job 0 command] [YOLO]')
      end

      it 'names the main job too (every job reads the same way)' do
        expect(described_class.job_tag(JobRegistry.new(logger:).add_job(kind: :main)))
          .to eq('[job 0 main]')
      end
    end

    it 'mode_badge is nil when the label is nil (safety check off)' do
      expect(described_class.mode_badge(mode_harness(nil))).to be_nil
    end

    def posture_harness(consent, stream, plan = nil)
      settings = Object.new
      settings.define_singleton_method(:command_mode_label) { consent }
      settings.define_singleton_method(:stream_mode_label) { stream }
      h = Object.new
      h.define_singleton_method(:settings) { settings }
      h.define_singleton_method(:plan_mode_label) { plan }
      h
    end

    it 'mode_badge brackets the bare label for display' do
      expect(described_class.mode_badge(mode_harness('MANUAL')))
        .to eq('[MANUAL]')
      expect(described_class.mode_badge(mode_harness('AUTO-APPROVE')))
        .to eq('[AUTO-APPROVE]')
      expect(described_class.mode_badge(mode_harness('YOLO'))).to eq('[YOLO]')
    end

    it 'mode_badge adds the stream tag alongside the consent tag' do
      harness = posture_harness('MANUAL', 'STREAM')
      expect(described_class.mode_badge(harness)).to eq('[MANUAL] [STREAM]')
    end

    it 'mode_badge shows only the stream tag when the consent label is nil' do
      expect(described_class.mode_badge(posture_harness(nil, 'STREAM')))
        .to eq('[STREAM]')
    end

    it 'mode_badge shows no stream tag when streaming is off' do
      expect(described_class.mode_badge(posture_harness('MANUAL', nil)))
        .to eq('[MANUAL]')
    end

    it 'mode_badge adds the plan tag alongside the consent and stream tags' do
      harness = posture_harness('MANUAL', 'STREAM', 'PLAN')
      expect(described_class.mode_badge(harness)).to eq('[MANUAL] [STREAM] [PLAN]')
    end

    it 'mode_badge shows no plan tag when planning is off' do
      expect(described_class.mode_badge(posture_harness('MANUAL', nil, nil)))
        .to eq('[MANUAL]')
    end

    it 'installs a badge when the harness only exposes the plan label' do
      harness = posture_harness(nil, nil, 'PLAN')
      loop_ = loop_with_harness(harness)
      loop_.ensure_spinner_running

      expect(loop_.visible_spinner.badge.call).to eq('[job 0 main] [PLAN]')
    end

    it 'installs a badge when the harness only exposes the stream label' do
      harness = posture_harness(nil, 'STREAM')
      loop_ = loop_with_harness(harness)
      loop_.ensure_spinner_running

      expect(loop_.visible_spinner.badge.call).to eq('[job 0 main] [STREAM]')
    end

    it 're-reads both tags on every frame (a mid-turn toggle shows at once)' do
      harness = posture_harness('MANUAL', nil)
      loop_ = loop_with_harness(harness)
      loop_.ensure_spinner_running
      badge = loop_.visible_spinner.badge

      expect(badge.call).to eq('[job 0 main] [MANUAL]')
      harness.settings.define_singleton_method(:command_mode_label) { 'YOLO' }
      harness.settings.define_singleton_method(:stream_mode_label) { 'STREAM' }
      expect(badge.call).to eq('[job 0 main] [YOLO] [STREAM]')
    end

    it 'does not replace an already running spinner' do
      loop_ = loop_with_harness(nil)
      first = UI::Spinner.new('first', nil, ui: loop_.ui)
      first.start
      loop_.spinner = first
      loop_.ensure_spinner_running

      expect(loop_.spinner).to equal(first)
      loop_.clear_spinner
    end

    it 'a rebuilt spinner re-plays the recorded spinner detail' do
      loop_ = loop_with_harness(nil)
      event = { type: :spinner_detail, origin: :task, job: 0,
                content: { message: 'Sending', suffix: 'ctx 9%' } }
      loop_.registry.record(event)
      loop_.render_event(event)
      loop_.clear_spinner
      loop_.ensure_spinner_running

      expect(loop_.visible_spinner.frame_line).to include('Sending')
    end

    it 'installs a live elapsed clock on the spinner' do
      loop_ = loop_with_harness(nil)
      loop_.ensure_spinner_running

      expect(loop_.visible_spinner.elapsed).to respond_to(:call)
    end

    it 'elapsed_label is nil before the worker has served a turn' do
      loop_ = loop_with_harness(nil)
      loop_.ensure_spinner_running

      expect(loop_.worker.elapsed_label).to be_nil
    end
  end

  # Spinner visibility is the SHOWN JOB's state, not the queue's (issue #286):
  # a shown job whose worker is in a round must draw frames even while its own
  # queued work still fills a queue, and a BACKGROUND job's events must never
  # make it flash. Frames are counted in the console sink - an installed
  # stand-in spinner is unobservable because #store_and_render replaces it
  # through #ensure_spinner_running.
  describe 'spinner visibility is the shown job state (issue #286)' do
    # A StringIO sink answers no #winsize, so a spinner resolves no width and
    # draws nothing at all: the sink must report a terminal size.
    def frame_sink
      Class.new(StringIO) do
        def winsize
          [24, 80]
        end
        def tty?
          true
        end
      end.new
    end

    # A frame is the erase-then-draw escape every render! write starts with.
    def frame_count(stdout)
      stdout.string.scan(/\r\e\[2K/).size
    end

    # A loop over a main job plus one BACKGROUND job, so a tick can be faced
    # with the registry inbox full of events the loop is NOT showing.
    def frame_loop
      registry = JobRegistry.new(logger:)
      main = registry.add_job(kind: :main)
      background = registry.add_job(kind: :command, requested_by: main)
      ui = UI::Console.new(stdout: frame_sink, stdin: StringIO.new)
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands: Object.new,
                                  input_path: InputPath.new(ui:, logger:), logger:)
      [loop_, main, background]
    end

    # The wait a submitted /compact or /retry spends: the round is admitted but
    # not yet dispatched (the worker parks, so the round's own announcement has
    # already been drained), the shown job is :running and its round is still
    # staged. The spinner must animate through the whole event-less wait.
    it 'animates while the shown job waits with its round still staged' do
      loop_, main, = frame_loop
      worker = loop_.worker
      event = QueuedEvent.build(kind: :compact, job_id: 0, block: -> { sleep 0.4 })
      worker.event_queue.post(event)
      main.mark_running
      worker.event_queue.admit_next(timeout: 0.3)
      worker.event_queue.dispatch(event)
      expect(main.running?).to be true

      loop_.drain_tick(loop_.shown_job)
      loop_.drain_tick(loop_.shown_job)

      expect(frame_count(loop_.ui.stdout)).to eq(2)
      worker.stop
    end

    it 'stays hidden while the shown job idles, whatever else fills the inbox' do
      loop_, _main, background = frame_loop
      background.push_event(type: :text, origin: :task, content: 'background')
      background.push_event(type: :spinner_detail, origin: :task,
                            content: { message: 'background wait' })
      expect(loop_.registry.inbox_empty?).to be false
      expect(loop_.shown_job.running?).to be false

      loop_.drain_tick(loop_.shown_job)

      expect(frame_count(loop_.ui.stdout)).to be_zero
      loop_.worker&.stop
    end

    # A :spinner_detail is the wait's live view, not output about to be printed:
    # it must not erase the spinner line it is re-pointing. Output that IS
    # printed still clears it first, and the next tick brings it back.
    it 'a spinner detail keeps the line; printed output clears it first' do
      loop_, main, = frame_loop
      worker = loop_.worker
      # The round is the worker's own: only its thread admits and dispatches
      # what is staged on this queue. The round reports a line, re-points the
      # spinner, and waits - so the loop has a live job to draw.
      worker.submit_block(kind: :compact, block: proc {
        w = Worker.current
        w.push_event(type: :text, origin: :task, content: 'second report')
        w.push_event(type: :spinner_detail, origin: :session_manager,
                     content: { message: 'Summarising again' })
        sleep 0.4
      })
      main.mark_running
      200.times do
        break if worker.turn_live?

        sleep 0.01
      end
      loop_.drain_tick(main) # the report line: one erase, then the line
      loop_.drain_tick(main)

      # One erase only: the frame, then the report line. The detail in between
      # re-points the frame instead of clearing it.
      expect(frame_count(loop_.ui.stdout)).to eq(1)
      worker.stop
    end
  end

  # issue #614: with streaming on, a wait re-points itself on every chunk, so a
  # drain batch routinely OPENS with a :spinner_detail - and the printed line
  # that follows it in the SAME batch landed on the spinner's own row. The erase
  # belongs to the PRINT, not to the tick's first event.
  describe 'a printed line never shares the spinner row (issue #614)' do
    # The erase-then-draw escape every frame starts with, used as a row boundary.
    def erase_seq
      "\r\e[2K"
    end

    # The sink must answer a terminal size, or a spinner frame is never drawn.
    def shared_sink
      Class.new(StringIO) do
        def winsize
          [24, 80]
        end
        def tty?
          true
        end
      end.new
    end

    # A round the worker is really inside: an idle worker clears a :running claim
    # no round of its own backs, and a turn's status line is only drawable while
    # a live round backs the claim.
    def running_round(loop_, main)
      worker = loop_.worker
      worker.submit_block(kind: :compact, block: -> { sleep 0.5 })
      main.mark_running
      200.times do
        break if worker.turn_live?

        sleep 0.01
      end
      worker
    end

    def shared_loop
      registry = JobRegistry.new(logger:)
      main = registry.add_job(kind: :main)
      background = registry.add_job(kind: :command, requested_by: main)
      ui = UI::Console.new(stdout: shared_sink, stdin: StringIO.new)
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands: Object.new,
                                  input_path: InputPath.new(ui:, logger:), logger:)
      [loop_, main, background]
    end

    it 'a status line after a spinner detail prints on its own row' do
      loop_, main, = shared_loop
      worker = running_round(loop_, main)
      # The wait's line is on screen: one tick drained a detail and drew the frame.
      worker.push_event(type: :spinner_detail, origin: :session_manager,
                        content: { message: 'Sending' })
      loop_.drain_tick(main)
      loop_.render_status_line(true)

      # The next batch carries the wait's NEXT detail and then the tool's own
      # status line - what streaming makes routine.
      worker.push_event(type: :spinner_detail, origin: :session_manager,
                        content: { message: 'Sending' })
      worker.push_event(type: :status_ok, origin: 'agent.send', content: 'sent to job #65')
      loop_.drain_tick(main)

      out = loop_.ui.stdout.string
      # The wait's frame really was on screen before the status arrived. The job
      # tag carries the run's live-peer count (#680), so the frame is matched by
      # pattern: a literal badge text moves with every marker the badge grows.
      expect(out).to match(/Sending\.\.\. \[job 0 main( \+\d+)?\]/)
      status = out.index('[agent.send]')
      erase  = out.rindex(erase_seq, status)
      expect(erase).not_to be_nil
      # The frame's row is handed over WHOLE: the status line starts at that
      # row's own column 0, with no frame text surviving in front of it.
      expect(out[(erase + erase_seq.length)...status]).to eq(UI::Renderer::INDENT)
      worker.stop
    end

    it "another job's event leaves the shown line alone" do
      loop_, main, background = shared_loop
      running_round(loop_, main)
      loop_.drain_tick(main) # nothing pending: one frame
      background.push_event(type: :text, origin: :task, content: 'not shown')
      loop_.drain_tick(main)
      loop_.render_status_line(true) # what the rest of the tick does

      # Nothing was printed for a foreign event, so nothing may have erased the
      # shown line either: every erase is followed by a drawn frame.
      out = loop_.ui.stdout.string
      expect(out).not_to include('not shown')
      expect(out.split(erase_seq)[1..]).to all(satisfy { |frame| !frame.strip.empty? })
      loop_.worker&.stop
    end
  end

  describe 'MainLoop#read_pending_note? with no harness (the guard, at unit level)' do
    # The CLI always builds the worker with the job's harness, so the
    # harness-less loop is not a production path any more. The guard itself is
    # still real and is pinned at unit level: a worker with no harness never
    # reads stdin, so nothing on the note path can consume a line the dialog
    # needs.
    it 'never polls stdin for a worker with no harness' do
      fake_in = Object.new
      def fake_in.input_pending?
        raise 'stdin must not be polled without a harness'
      end
      def fake_in.gets
        raise 'stdin must not be read without a harness'
      end

      ui = UI::Console.new(stdout: StringIO.new, stdin: fake_in)
      # The job has no harness, so the loop's lazy worker has none either:
      # read_pending_note? must not touch stdin.
      loop_ = spec_loop(input_path: InputPath.new(ui:, logger:), ui:)

      expect { loop_.read_pending_note? }.not_to raise_error
    end
  end

  # Mid-turn command dispatch (issue #286): in edit mode a "/command" submit
  # runs through the run's CommandHandler on the main thread (the loop IS the
  # main thread), NOT the note path - this is what removes the old /yolo
  # note-gesture hack (#221/#267): /yolo is now just a command. Bare text keeps
  # the note route exactly. Design: doc/unified_loop_design.md.
  describe 'MainLoop mid-turn command dispatch (issue #286)' do
    # A stand-in CommandHandler mirroring the real CommandHandler#dispatch:
    # it classifies the line and consumes a "/command" (recorded in seen) or a
    # "!cmd" (recorded in bangs), returning nil for both; a bare line returns
    # :text so the loop commits it as a steering note.
    def fake_handler
      handler = Object.new
      def handler.dispatch(text, **)
        stripped = text.to_s.strip
        if stripped.start_with?("/")
          (@seen ||= []) << text
          nil
        elsif stripped.start_with?("!")
          (@bangs ||= []) << stripped[1..].to_s.strip
          nil
        else
          :text
        end
      end
      def handler.seen
        @seen || []
      end
      def handler.bangs
        @bangs || []
      end
      handler
    end

    # A stand-in harness whose session manager records the instructions its
    # turns ran: the worker's :submit round calls run_prompt with the submit's
    # text, so what lands here proves an idle submit ran as its own turn.
    def note_harness
      recorded = []
      manager  = Class.new do
        # Job#attach_harness wires the manager to its job, as for a real one.
        attr_accessor :owner_job

        def initialize(recorded)
          @recorded = recorded
        end

        def run_prompt(instruction)
          @recorded << instruction
        end
      end.new(recorded)
      Class.new do
        def initialize(manager, recorded)
          @manager  = manager
          @recorded = recorded
        end

        def session_manager = @manager
        def notes = @recorded
      end.new(manager, recorded)
    end

    # Drive read_pending_note? for one submitted block. The loop shares one input
    # path (the read read_pending_note? uses), and read_pending_note? commits the result
    # itself, where a "/command" diverges from a bare note.
    # The editor consumes its one submitted block and then reports EOF, the way
    # a real one-shot read does: a drain tick's own read_pending_note? must not read
    # the SAME block a second time (it would commit the note twice).
    def loop_for_submit(text, commands: fake_handler)
      editor = instance_double(UI::Editor)
      reads = [UI::Editor::EDITOR_RESULT.new(text, :submitted, nil),
               UI::Editor::EDITOR_RESULT.new(nil, :eof)]
      allow(editor).to receive(:read_multiline) do
        reads.shift || UI::Editor::EDITOR_RESULT.new(nil, :eof)
      end
      stdin = StringIO.new
      def stdin.input_pending?
        true
      end
      ui   = UI::Console.new(stdout: StringIO.new, stdin: stdin)
      path = InputPath.new(ui: ui, editor: editor, logger:)
      loop_, worker = worker_loop(ui:, input_path: path, commands:)
      # The harness is wired on the JOB, so the turn's session manager - the
      # claim point - is the double's, exactly as Job#attach_harness wires it.
      worker.job.attach_harness(note_harness)
      worker.harness = worker.job.harness
      loop_
    end

    # note_harness is wired onto the job (not only the worker) so the turn's
    # session manager - the claim point - is the double's.
    it "sends a '/command' submit to the handler, not the note path" do
      loop_ = loop_for_submit('/yolo')

      loop_.read_pending_note?

      expect(loop_.commands.seen).to eq(['/yolo'])
      expect(loop_.worker.harness.notes).to be_empty # never injected as a steering note
    end

    # A bare submit with NO live turn is not steering for some later turn: the
    # idle worker reads its own state, sees no round of its own is live, and
    # runs the text as a turn of its own - the next prompt the user meant.
    it 'runs a bare submit on an idle worker as its own turn, never via the handler' do
      loop_ = loop_for_submit('please run it with yolo off')
      worker = loop_.worker

      loop_.read_pending_note?
      expect(loop_.commands.seen).to be_empty
      # commit_note acked the line on the console.
      expect(loop_.ui.stdout.string).to include('please run it with yolo off')

      # The worker ran it as a run_prompt round on its own thread.
      deadline = Time.now + 2.0
      while worker.harness.notes.empty? && Time.now < deadline
        loop_.drain_tick(loop_.shown_job)
      end
      expect(worker.harness.notes).to eq(['please run it with yolo off'])
      expect(worker.job.event_queue.pending_kinds).to be_empty
      worker.stop
    end

    # While a turn IS live the note waits in the job inbox: the round's live
    # request boundary (Worker#take_held_notes) claims it there and the
    # turn's next request carries it to the model.
    it 'holds a bare submit in the job inbox while a turn is live' do
      loop_ = loop_for_submit('please run it with yolo off')
      worker = loop_.worker
      loop_.begin_turn(
        QueuedEvent.build(kind: :compact, job_id: 0, block: -> { sleep 0.2 }))
      200.times do
        break if worker.turn_live?

        sleep 0.01
      end

      loop_.read_pending_note?
      expect(loop_.commands.seen).to be_empty
      expect(loop_.shown_job.event_queue.staged_size).to eq(0)
      # The note sits in the job's INBOX, unstaged: only the live worker may
      # admit it, so the main thread reads the probes rather than the window.
      expect(loop_.shown_job.event_queue.inbox_empty?).to be false
      expect(loop_.shown_job.inbox_empty?).to be false
      expect(loop_.worker.harness.notes).to be_empty
      worker.stop
    end

    it 'routes /yolo on to the handler as a command, not a loop gesture' do
      loop_ = loop_for_submit('/yolo on')

      loop_.read_pending_note?

      expect(loop_.commands.seen).to eq(['/yolo on'])
      expect(loop_.worker.harness.notes).to be_empty
    end

    # The loop always dispatches a "/command" submit to its commands object:
    # increment 3 removed the old "no handler wired" fall-through to the note
    # path (the loop is always built with the run's CommandHandler).
    it 'routes a /command to the commands object even in a unit-test loop' do
      loop_ = loop_for_submit('/stream')

      loop_.read_pending_note?

      expect(loop_.commands.seen).to eq(['/stream'])
      expect(loop_.worker.harness.notes).to be_empty
    end

    # #647: the live note read used to special-case only "/", so a "!cmd" typed
    # while a turn runs fell through to commit_note and reached the model as a
    # steering note. InputKind classifies it as a bang, so the loop routes it to
    # the bang path on the main thread - and it never becomes a note.
    it "routes a '!cmd' submit to the bang path, not the note path" do
      loop_ = loop_for_submit('! ls -la')

      loop_.read_pending_note?

      expect(loop_.commands.bangs).to eq(['ls -la'])
      expect(loop_.commands.seen).to be_empty
      # Never injected as a steering note, and the loop never acked it as one.
      expect(loop_.worker.harness.notes).to be_empty
      expect(loop_.ui.stdout.string).not_to include('got it')
      expect(loop_.shown_job.buffer.tail.map(&:content)).not_to include('! ls -la')
    end
  end

  # issue #298: Ctrl+G inside the MID-TURN note editor hands the buffer to the
  # external editor. The note path keeps the hand-off the same way it keeps an
  # Esc'd buffer - back into the worker's note draft, prefilled the next time
  # the note editor opens - and NOT committed as a note: an editor round-trip
  # is not a submission, and a note that reaches the model just because an
  # editor was closed would inject text the user never sent.
  describe 'MainLoop#read_pending_note? and the Ctrl+G hand-off (issue #298)' do
    let(:note_harness) do
      Class.new do
        attr_reader :notes

        def initialize
          @notes = []
        end

        def user_note_text=(text)
          @notes << text
        end
      end.new
    end

    def stubbed_pending_stdin
      io = StringIO.new
      def io.input_pending?
        true
      end
      io
    end

    # A worker with its note editor stubbed: read_pending_note? is driven directly,
    # so no turn and no real terminal are needed.
    def loop_with_note_editor(result)
      editor = instance_double(UI::Editor)
      allow(editor).to receive(:read_multiline)
        .and_return(UI::Editor::EDITOR_RESULT.new(result[:text], result[:status],
                                                  result[:note]))
      ui = UI::Console.new(stdout: StringIO.new, stdin: stubbed_pending_stdin)
      path = InputPath.new(ui: ui, editor: editor, logger:)
      # The loop consults the dispatcher for every note read (#661); a bare
      # line returns :text, so the loop commits it (this block only exercises
      # the editor round-trip, never the commit).
      commands = Object.new
      def commands.dispatch(_text, **) = :text
      loop_, worker = worker_loop(ui:, input_path: path, commands:)
      worker.harness = note_harness
      [loop_, editor]
    end

    # issue #561: the mid-turn read shares the run's InputPath, whose prompt is
    # the idle PROMPT - two spaces, a CONTINUATION marker that reads fine under
    # a modeline ending ' > ' but is invisible with nothing above it. A lone
    # dead-keypress opens the editor (the #473 raw hold), and with no label the
    # turn just looked frozen. The read must state a visible prompt of its own.
    it 'labels the mid-turn read so an opened editor is visible' do
      loop_, editor = loop_with_note_editor(text: 'a note', status: :submitted)

      loop_.read_pending_note?

      expect(editor).to have_received(:read_multiline)
        .with(prompt: MainLoop::NOTE_PROMPT, prefill: nil)
      expect(MainLoop::NOTE_PROMPT).to include('>')
    end

    it 'keeps the edited text as the note draft instead of committing it' do
      loop_, _editor = loop_with_note_editor(
        text: 'draft from vim', status: :edited, note: 'edited with vim'
      )

      loop_.read_pending_note?

      expect(loop_.shown_job.note_draft).to eq('draft from vim')
      expect(note_harness.notes).to be_empty
    end

    it 'prefills the draft on the next note read (the round-trip is not lost)' do
      loop_, editor = loop_with_note_editor(
        text: 'draft from vim', status: :edited, note: 'edited with vim'
      )
      allow(editor).to receive(:read_multiline).and_return(
        UI::Editor::EDITOR_RESULT.new('draft from vim', :edited, 'edited with vim'),
        UI::Editor::EDITOR_RESULT.new('draft from vim', :empty, nil)
      )

      loop_.read_pending_note?
      loop_.read_pending_note?

      expect(editor).to have_received(:read_multiline).with(
        prefill: 'draft from vim', prompt: MainLoop::NOTE_PROMPT
      )
      expect(note_harness.notes).to be_empty
    end

    # issue #469 follow-up: the draft-kept aside is a :note role line, not a
    # hand-indented string - same bytes, but the indent (and the wrap of a
    # longer note) belong to the renderer.
    it 'the idle round-trip aside prints as the :note role line, byte-identical' do
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      loop_ = spec_loop(ui: ui)

      loop_.idle_read_eof_result?(UI::Editor::EDITOR_RESULT.new('draft', :edited, 'edited with vim'))

      line = "  (edited with vim - draft kept; press the submit key to send)"
      expect(ui.stdout.string).to eq("#{line}\n")
    end
  end

  # issue #473: the loop holds a REAL-TTY stdin in raw mode so a lone
  # keypress makes input_pending? true and the note editor opens (the Linux/
  # KDE symptom: cooked tty line-buffers, so the peek never fired). The
  # guard must reach only a stream that answers BOTH #raw (io/console) and
  # a true #tty? - every spec stdin (StringIO, IO.pipe, Object, the
  # FakePendingStdin wrapper) fails one of those and must be left untouched,
  # otherwise the whole note suite above would call raw! on a pipe.
  describe 'MainLoop#hold_raw_stdin (issue #473 raw-mode guard)' do
    def loop_with_stdin(stdin)
      ui = UI::Console.new(stdout: StringIO.new, stdin: stdin)
      spec_loop(ui: ui)
    end

    # The host gate decides whether the hold is even attempted; specs run on a
    # Windows box, so they stub it to exercise both shapes deterministically.
    def with_host(supported)
      allow(described_class).to receive(:raw_hold_host_supported?)
        .and_return(supported)
    end

    # A fully capable POSIX-tty stdin: raw + tty? + input_pending? (the peek
    # consumes raw mode). Held ONLY when the host can keep Ctrl+C a signal.
    def posix_tty_stdin
      raw_called = false
      stdin = Object.new
      stdin.define_singleton_method(:tty?) { true }
      stdin.define_singleton_method(:raw) { true }
      stdin.define_singleton_method(:input_pending?) { false }
      stdin.define_singleton_method(:raw!) { |**_o| raw_called = true }
      stdin.define_singleton_method(:cooked!) { :cooked }
      [stdin, -> { raw_called }]
    end

    # issue #473 Ctrl+C regression, the real cause: msys2 answers EVERY
    # capability the old #input_pending? gate checked (it IS a pty), yet a
    # Windows console cannot turn Ctrl+C into SIGINT under raw(intr:true) - the
    # held 0x03 byte opens the note editor and the turn never aborts. So on a
    # Windows host the stdin must stay COOKED (pre-#473 Ctrl+C behaviour) even
    # for a tty that answers every capability.
    it 'holds nothing on a host where Ctrl+C cannot abort, fully capable tty included' do
      with_host(false)
      stdin, raw_called = posix_tty_stdin

      expect(loop_with_stdin(stdin).hold_raw_stdin).to be_nil
      expect(raw_called.call).to be(false)
    end

    # On a POSIX host (Linux/KDE) the same tty IS held: that is the steering fix.
    it 'holds a fully capable tty when the host supports the hold' do
      with_host(true)
      stdin, raw_called = posix_tty_stdin

      held = loop_with_stdin(stdin).hold_raw_stdin
      expect(held).to equal(stdin)
      expect(raw_called.call).to be(true)
      expect(held.cooked!).to eq(:cooked)
    end

    # Capability guards still apply even when the host gate would allow it.
    it 'holds nothing for a non-raw tty even on a supporting host' do
      with_host(true)
      stdin = Object.new
      def stdin.tty? = true
      # no #raw defined
      expect(loop_with_stdin(stdin).hold_raw_stdin).to be_nil
    end

    it 'holds nothing when tty? is false (a redirected stdin)' do
      stdin = Object.new
      def stdin.tty? = false
      def stdin.raw!(*_args) = raise 'raw! must not be called on a non-tty'
      expect(loop_with_stdin(stdin).hold_raw_stdin).to be_nil
    end

    it 'holds nothing for a StringIO (no #raw, no #tty?); note suite untouched' do
      expect(loop_with_stdin(StringIO.new).hold_raw_stdin).to be_nil
    end

    # A tty whose mode change raises (some PTYs): steering degrades to the
    # pre-fix behaviour rather than taking the turn down with it.
    it 'returns nil when a tty refuses the raw mode change' do
      with_host(true)
      stdin = Object.new
      stdin.define_singleton_method(:tty?) { true }
      stdin.define_singleton_method(:raw) { true }
      stdin.define_singleton_method(:input_pending?) { false }
      stdin.define_singleton_method(:raw!) { raise Errno::ENOTTY, 'refused' }
      expect(loop_with_stdin(stdin).hold_raw_stdin).to be_nil
    end
  end

  # The loop is the queue's reader for EVERY job: it records all of them and
  # renders only the job it shows. doc/task_model_design.md.
  describe 'the loop polls all jobs and shows one (issue #286)' do
    def two_jobs
      registry = JobRegistry.new(logger:)
      main = registry.add_job(kind: :main)
      [registry, main, registry.add_job(kind: :command, requested_by: main)]
    end

    def loop_for(registry, _job, commands: Object.new)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:, input_path: InputPath.new(ui:, logger:), logger:)
    end

    # A finished drain hands the turn's error (nil when there was none) to the
    # commands object; a plain Object stand-in has no reporter.
    def turn_commands
      commands = Object.new
      def commands.report_turn_error(_job, _error); end
      commands
    end

    # The drain state as a spec drives it (no run loop, no modal turn mode):
    # tick until the followed job's :done, then report. The error is CARRIED,
    # exactly like #run's own local - a tick fills its slot and the finished
    # drain reads that same slot back.
    def drain_to(loop_, job = loop_.shown_job)
      slot = []
      loop_.drain_tick(job, slot)
      loop_.report_finished_turn(job, slot[0])
    end

    it 'next_event records a foreign event into its own job and returns it' do
      registry, main, other = two_jobs
      loop_ = loop_for(registry, main)
      other.push_event(type: :text, origin: :task, content: 'from job 1')
      main.push_event(type: :text, origin: :task, content: 'mine')

      event = loop_.next_event(0)

      expect(event[:content]).to eq('from job 1')
      # The foreign event landed in ITS OWN buffer and never reached the shown one.
      expect(other.buffer.tail.map(&:content)).to eq(['from job 1'])
      expect(main.buffer.tail).to be_empty
    end

    it 'next_event returns nil only when the inbox is empty' do
      registry, main, other = two_jobs
      loop_ = loop_for(registry, main)
      other.push_event(type: :text, origin: :task, content: 'from job 1')

      expect(loop_.next_event(0)[:type]).to eq(:text)
      expect(other.buffer.tail.map(&:content)).to eq(['from job 1'])
    end

    # A background job finishing is recorded and its result delivered, but it does
    # not end the loop: the shown job's turn is still running.
    it 'a foreign :done is recorded and does not end the drain' do
      registry, main, other = two_jobs
      loop_ = loop_for(registry, main, commands: turn_commands)
      other.push_event(type: :done, result: 'child answer')
      main.mark_running

      drain_to(loop_)

      expect(other.finished?).to be true
      expect(other.result).to eq('child answer')
      expect(loop_.ui.stdout.string).not_to include('child answer')
    end

    # The worker belongs to its JOB: a foreground switch repoints which job the
    # loop shows and NEVER stops a worker - each job keeps its own Worker alive
    # across the switch.
    it "a foreground switch never stops a job's worker" do
      registry, main, other = two_jobs
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      main_worker = registry.worker_for(main)
      other_worker = registry.worker_for(other)
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands: Object.new,
                                  input_path: InputPath.new(ui:, logger:), logger:)

      registry.foreground = other.id

      expect(loop_.shown_job).to equal(other)
      expect(loop_.worker).to equal(other_worker)
      expect(main_worker.alive?).to be true
      expect(other_worker.alive?).to be true
      loop_.registry.jobs.each { |j| j.worker&.stop }
    end
  end

  # A background job's ui.dialog is a request for a HUMAN to confirm (a
  # sub-agent asks its PARENT with agent.send, so a dialog reaching the loop is
  # the "only a person can answer" case). It is escalated to the user - shown
  # with a short replay of the sub-agent's context - never cancelled in silence,
  # and never over a live foreground turn (held and flagged instead).
  describe 'MainLoop#handle_request and a background dialog (issue #633)' do
    it 'escalates a background dialog to the user instead of cancelling it' do
      loop_, background = dialog_loop
      dialog = dialog_double('confirmed')
      stub_dialog_input(loop_)

      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: }
      )
      loop_.send(:service_active_dialog)

      # Not cancelled: the answer came back to the background job, and a short
      # replay of its context was shown first so the ask is answerable.
      expect(background.take_value(0)).to eq('confirmed')
      expect(loop_.ui.stdout.string).to include('needs your input')
    end

    # Owner rule: ONE dialog is on screen at a time and everything else waits
    # behind it. A live foreground turn is NOT a reason to hold - the ask belongs
    # to a person, and holding it behind a turn is what left a sub-agent parked
    # with nothing on the status line while its parent looked normal (#753).
    it 'serves a background dialog even over a live foreground turn' do
      loop_, background = dialog_loop
      allow(loop_).to receive(:turn_busy?).and_return(true)
      dialog = dialog_double('confirmed')
      stub_dialog_input(loop_)

      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: }
      )
      loop_.send(:service_active_dialog)

      expect(background.take_value(0)).to eq('confirmed')
      # Served rather than held behind anything: once it is answered the queue
      # holds nothing.
      expect(dialog_queue(loop_)).to be_empty
    end

    # A held ask is ANNOUNCED when it is held: the queue is loop state the user
    # cannot see, and one that surfaces later - the moment the dialog in front of
    # it closes - reads as a different dialog entirely.
    it 'announces a dialog held behind the open one, with the route to it' do
      loop_, background = dialog_loop
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('first') }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('second') }
      )

      expect(loop_.ui.stdout.string).to include('held behind the open dialog')
      expect(loop_.ui.stdout.string).to include('/dialog reaches it')
    end

    # The queue's promotion, without a turn in the way: the held ask is served
    # when the dialog in front of it closes.
    it 'serves a held background dialog once the open one is answered' do
      loop_, background = dialog_loop
      stub_dialog_input(
        loop_,
        UI::Editor::EDITOR_RESULT.new('1', :submitted),
        UI::Editor::EDITOR_RESULT.new('2', :submitted)
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('first') }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('second') }
      )
      loop_.send(:service_active_dialog)
      loop_.send(:service_active_dialog)

      expect([background.take_value(0), background.take_value(0)]).to eq(%w[first second])
    end

    # The dialog head names the asking job, so a sub-agent's ask is not confused
    # with the shown job's own dialog when both are on screen (#633).
    it 'names the asking job on the dialog head' do
      loop_, background = dialog_loop
      stamped = nil
      d = dialog_double('confirmed')
      d.define_singleton_method(:source=) { |v| stamped = v }
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: d }
      )
      expect(stamped).to eq("job #{background.id} #{background.kind}")
    end

    it 'drains other jobs while a dialog is active (issue #639)' do
      loop_, background = dialog_loop
      dialog = dialog_double('confirmed')
      stub_dialog_input(loop_)

      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: }
      )

      # The dialog is active but NOT answered yet - the drain is free.
      expect(served_dialog(loop_)).not_to be_nil
      expect(background.take_value(0)).to be_nil

      # Another job posts events while the dialog waits for input: the drain
      # processes them instead of being blocked inside perform_direct.
      main = loop_.shown_job
      other = loop_.registry.add_job(kind: :command, requested_by: main)
      other.push_event(type: :text, origin: :task, content: 'drained during dialog')

      ended = loop_.drain_tick(main)
      expect(ended).to be false
      # The event was consumed from the inbox and stored in the other job's buffer.
      expect(other.buffer.tail(1).first.content).to eq('drained during dialog')

      # The dialog can still be resolved after draining other events.
      loop_.send(:service_active_dialog)
      expect(background.take_value(0)).to eq('confirmed')
    end

    it 'defers a second dialog while one is already active' do
      loop_, background = dialog_loop
      d1 = dialog_double('first')
      d2 = dialog_double('second')
      stub_dialog_input(loop_,
                        UI::Editor::EDITOR_RESULT.new('1', :submitted),
                        UI::Editor::EDITOR_RESULT.new('2', :submitted))

      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: d1 }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: d2 }
      )

      # The second ask waits BEHIND the head, in the same queue.
      expect(dialog_queue(loop_).size).to eq(2)

      # Finish the first: the second takes the head.
      loop_.send(:service_active_dialog)
      expect(background.take_value(0)).to eq('first')
      expect(dialog_queue(loop_).size).to eq(1)

      # Finish the second.
      loop_.send(:service_active_dialog)
      expect(background.take_value(0)).to eq('second')
      expect(dialog_queue(loop_)).to be_empty
    end

    # The steering-note case that silently lost a line: while the turn waits on
    # a dialog its worker is blocked in the reply pop and dispatches NOTHING, so
    # posting the note on that queue meant no drain ever ran to take it. The
    # note waits in the job's inbox and the resumed round takes it at its next
    # safe point (TurnRunner claims held notes at the top of every iteration).
    it 'holds a note submitted during a pending dialog in the job inbox' do
      registry = JobRegistry.new(logger:)
      main = registry.add_job(kind: :main)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands: Object.new,
                                  input_path: InputPath.new(ui:, logger:), logger:)
      worker = loop_.worker # live, as in a real run
      main.mark_running
      main.mark_awaiting

      loop_.commit_input('steer me')

      expect(main.event_queue.inbox_empty?).to be false
      # Nothing has been staged: the note is the LIVE worker's to admit, and a
      # blocked worker dispatches nothing, so it stays in the inbox.
      expect(main.event_queue.staged_size).to eq(0)
      worker.stop
    end

  end

  # The dialog is a MODE of the main loop (#740): a third status-line frame, an
  # answer read through the ONE input path, and "/command" / "!cmd" lines that
  # run while the dialog stays open.
  describe 'the dialog mode of the loop (#740)' do
    it 'runs a /command typed during a dialog and keeps the dialog open' do
      loop_, background = dialog_loop
      dialog = dialog_double('confirmed')
      seen = []
      loop_.commands.define_singleton_method(:dispatch) do |text, **|
        stripped = text.to_s.strip
        if stripped.start_with?('/')
          seen << stripped
          nil # consumed: a command, not the answer
        else
          :text # a bare line is the dialog's answer
        end
      end
      stub_dialog_input(loop_,
                        UI::Editor::EDITOR_RESULT.new('/stream', :submitted),
                        UI::Editor::EDITOR_RESULT.new('1', :submitted))

      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: }
      )
      loop_.send(:service_active_dialog) # the command runs; no answer yet

      expect(seen).to eq(['/stream'])
      expect(background.take_value(0)).to be_nil
      expect(served_dialog(loop_)).not_to be_nil

      loop_.send(:service_active_dialog) # the bare line is the answer
      expect(background.take_value(0)).to eq('confirmed')
    end

    it 'cancels the dialog on EOF without ending the run' do
      loop_, background = dialog_loop
      dialog = dialog_double('confirmed')
      stub_dialog_input(loop_, UI::Editor::EDITOR_RESULT.new(nil, :eof))

      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: }
      )
      loop_.send(:service_active_dialog)

      # The asking job learns the user declined; the run keeps looping.
      expect(background.take_value(0)).to eq(UI::Dialog::CANCEL_VALUE)
      expect(dialog_queue(loop_)).to be_empty
    end

    it 'keeps an editor round-trip as the draft and prefills the next read' do
      loop_, background = dialog_loop
      dialog = dialog_double('confirmed')
      reads = []
      allow(loop_.input_path).to receive(:read) do |prefill: nil, prompt: nil|
        reads << [prefill, prompt]
        reads.size == 1 ?
          UI::Editor::EDITOR_RESULT.new('draft from vim', :edited, 'edited with vim') :
          UI::Editor::EDITOR_RESULT.new('1', :submitted)
      end

      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: }
      )
      loop_.send(:service_active_dialog) # round-trip: kept, not answered

      expect(background.take_value(0)).to be_nil
      expect(served_dialog(loop_)[:draft]).to eq('draft from vim')

      loop_.send(:service_active_dialog) # the next read carries the draft
      expect(reads.last).to eq(['draft from vim', UI::Editor::DIALOG_PROMPT])
      expect(background.take_value(0)).to eq('confirmed')
    end

    it 'draws the dialog frame over the turn and idle lines' do
      loop_, background = dialog_loop
      dialog = dialog_double('confirmed')
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: }
      )

      loop_.render_status_line(false) # would be the idle line
      frame = loop_.visible_spinner.frame_line
      expect(frame).to start_with(MainLoop::DIALOG_SPINNER_GLYPH)
      expect(frame).to include('dialog: Pick one')
      # The frame's job tag is the SHOWN job's - the status line's tag names the
      # shown job in every frame; the asking job is named on the dialog head.
      expect(frame).to include('[job 0 main +1]')
      expect(frame).not_to include('[job 1 command]')

      loop_.render_status_line(true) # a live turn: the dialog still wins
      expect(loop_.visible_spinner.frame_line)
        .to start_with(MainLoop::DIALOG_SPINNER_GLYPH)
    end

    it 'the dialog frame counts the dialogs held behind it' do
      loop_, background = dialog_loop
      loop_.handle_request({ type: :__request__, kind: :dialog, job: background.id,
                             dialog: dialog_double('first') })
      loop_.handle_request({ type: :__request__, kind: :dialog, job: background.id,
                             dialog: dialog_double('second') })

      loop_.render_status_line(false)

      expect(loop_.visible_spinner.frame_line).to include('[1 dialog(s) waiting]')
    end

    it '/dialog re-prints the open header and lists what waits behind it' do
      loop_, background = dialog_loop
      headers = 0
      dialog = dialog_double('confirmed')
      dialog.define_singleton_method(:render_header) do |_ui|
        headers += 1
      end
      loop_.handle_request({ type: :__request__, kind: :dialog, job: background.id,
                             dialog: })
      loop_.handle_request({ type: :__request__, kind: :dialog, job: background.id,
                             dialog: dialog_double('held') })

      expect(loop_.dialog_waiting?).to be true
      loop_.redraw_dialog
      # start_dialog printed the header once; /dialog prints it again.
      expect(headers).to eq(2)
      expect(loop_.ui.stdout.string).to include('[job 1 command]') # the held one
    end

    it 'the loop is not waiting on a dialog when none is open or held' do
      loop_, = dialog_loop

      expect(loop_.dialog_waiting?).to be false
    end
  end

  # The drain is a STATE of the run loop, not a modal turn mode (issue #286
  # increment 4c): #begin_turn posts a QueuedEvent on the worker's EventQueue
  # and the loop's drain ticks (#drain_tick / #drain_finished?)
  # render the queue until the shown job's :done. #drain_to mirrors what one
  # run of #run does.
  describe 'MainLoop drain state (issue #286 steps 3-4)' do
    def turn_loop(harness: nil)
      registry = JobRegistry.new(logger:)
      registry.add_job(kind: :main, harness:)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      commands = Object.new
      def commands.report_turn_error(_job, _error); end
      MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:, input_path: InputPath.new(ui:, logger:), logger:)
    end

    # The drain state as a spec drives it: submit, tick until the followed
    # job's :done, then report. The error is CARRIED, exactly like #run's own
    # local - a tick fills its slot and the finished drain reads that same
    # slot back (a by-value local could never see the fill).
    def drain_to(loop_, job)
      slot = []
      ended = nil
      ended = loop_.drain_tick(job, slot) until ended
      loop_.report_finished_turn(job, slot[0])
    end

    it 'runs the block on the worker and drains its events to :done' do
      loop_ = turn_loop
      seen = nil
      drain_to(loop_, loop_.begin_turn(
        QueuedEvent.build(kind: :compact, job_id: 0,
                          block: -> { Worker.current.push_event(
                            type: :text, origin: :task, content: 'working')
                                     seen = Thread.current.name })
      ))

      expect(loop_.ui.stdout.string).to include('working')
      expect(seen).to eq('job-0')
      expect(loop_.shown_job.buffer.tail.map(&:content)).to include('working')
    end

    it 'reports a worker error through the handler and keeps the loop alive' do
      reported = nil
      registry = JobRegistry.new(logger:)
      registry.add_job(kind: :main)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      commands = Object.new
      commands.define_singleton_method(:report_turn_error) do |job_, error|
        reported = [job_.id, error]
      end
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:, input_path: InputPath.new(ui:, logger:), logger:)

      drain_to(loop_, loop_.begin_turn(
        QueuedEvent.build(kind: :compact, job_id: 0, block: -> { raise 'boom' })))

      expect(reported).to eq([0, 'RuntimeError: boom'])
      expect(loop_.worker.alive?).to be true # the worker parks on for the next turn
    end

    it 'drains events pushed in the :done window' do
      loop_ = turn_loop
      drain_to(loop_, loop_.begin_turn(
        QueuedEvent.build(kind: :compact, job_id: 0, block: -> {
          Worker.current.push_event(type: :text, origin: :task, content: 'late')
          Worker.current.push_event(type: :text, origin: :task, content: 'done-side')
        })))

      expect(loop_.ui.stdout.string).to include('late')
      expect(loop_.ui.stdout.string).to include('done-side')
    end

    # step 3: a mid-turn command posts a block-kind QueuedEvent on the live
    # turn's worker EventQueue; the worker services it as a mini-turn INSIDE
    # the live turn (before its :done), so the job is never finished out from
    # under the turn and the turn keeps running.
    describe 'the block-event path (issue #286 step 3)' do
      def request_harness
        harness = Object.new
        harness.define_singleton_method(:settings) do
          Class.new do
            def output_palette = nil
            def markdown?      = false
            def markdown_max_width = nil
          end.new
        end
        harness.define_singleton_method(:logger) { Logger.new(File::NULL) }
        harness
      end

      it 'routes a block event straight onto the worker queue, off the console' do
        harness = request_harness
        loop_ = turn_loop(harness:)

        drain_to(loop_, loop_.begin_turn(
          QueuedEvent.build(kind: :compact, job_id: 0, block: -> {
            loop_.request_event(kind: :compact,
                                block: -> { harness.session_manager.compact_session })
            nil
          })))

        # The event went onto the worker's own EventQueue, not the outbox the
        # drain reads - and the worker serviced it inside the turn, so nothing
        # is left staged and the console never saw an envelope.
        expect(loop_.worker.event_queue.staged_empty?).to be true
        expect(loop_.worker.event_queue.inbox_empty?).to be true
        expect(loop_.ui.stdout.string).not_to include('compact')
      end

      it 'services the requested work on the worker thread inside the live turn' do
        harness = request_harness
        manager = Object.new
        manager.instance_variable_set(:@ran_on, nil)
        manager.define_singleton_method(:ran_on) { @ran_on }
        manager.define_singleton_method(:compact_session) do
          @ran_on = Thread.current.name
          { summary: 'S', before: 9, after: 3, retained: 0 }
        end
        harness.define_singleton_method(:session_manager) { manager }
        loop_ = turn_loop(harness:)
        reported = []
        loop_.commands.define_singleton_method(:report_turn_error) do |job, error|
          reported << [job.id, error]
        end

        drain_to(loop_, loop_.begin_turn(
          QueuedEvent.build(kind: :compact, job_id: 0, block: -> {
            loop_.request_event(kind: :compact,
                                block: -> { harness.session_manager.compact_session })
          })))

        expect(harness.session_manager.ran_on).to eq('job-0')
        # The round's :done ends the FOREGROUND job's TURN, not the job: it is
        # not finished, so the next prompt still has it.
        expect(loop_.shown_job.finished?).to be false
        expect(reported).to eq([[0, nil]])
      end

      it 'keeps live-ness on the JOB, not on the loop' do
        loop_ = turn_loop
        job = loop_.shown_job
        live = nil
        drain_to(loop_, loop_.begin_turn(
          QueuedEvent.build(kind: :compact, job_id: 0,
                            block: -> { live = job.running? })))

        expect(live).to be true
        # The foreground job is no longer finished by its turn :done, so its
        # :running claim clears via the idle worker repair, not the finish.
        # Live-ness stays the JOB's status: once the round ends it is not live.
        deadline = Time.now + 5
        sleep 0.05 while job.running? && Time.now < deadline
        expect(job.running?).to be false
      end
    end
  end

  # Ctrl+C semantics (the increment-3 regression the owner hit): an interrupt
  # during a LIVE turn aborts the TURN and the run re-prompts; an interrupt AT
  # the idle read is the quit gesture (like Ctrl-D) and re-raises for the CLI.
  # The real loop is driven here with trap_int: false - the run's own SIGINT
  # handler would hijack the process's Ctrl+C (rspec's included), so the specs
  # inject the Interrupt where a SIGINT would land: the worker thread, or the
  # main thread. commands.handle mirrors CommandHandler#handle: a bare submit
  # submits the turn and returns the job the loop drains.
  describe 'MainLoop#run interrupt semantics (turn abort vs run exit, #286 4c)' do
    def interrupt_loop(mode)
      registry = JobRegistry.new(logger:)
      registry.add_job(kind: :main)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      errors = []
      commands = Object.new
      def commands.exiting? = false
      commands.define_singleton_method(:report_turn_error) { |_job, error| errors << error }
      input_path = InputPath.new(ui:, logger:)
      reads = 0
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:, input_path:, logger:)
      commands.define_singleton_method(:handle) do |_text|
        # The loop builds the shown job's worker lazily; give it a real turn
        # whose block raises Interrupt, the way a SIGINT landing on the worker
        # thread does.
        loop_.worker.submit_block(
          kind: :compact, block: -> { raise Interrupt })
        # Live-ness is the JOB's status, marked synchronously like begin_turn.
        registry.foreground_job.mark_running
        registry.foreground_job
      end
      allow(input_path).to receive(:read) do
        reads += 1
        if mode == :at_read
          # The quit gesture lands on the MAIN thread (where a SIGINT hits);
          # a helper thread raises it while this read call is in flight, so no
          # trap and no real console read is involved.
          Thread.new { sleep 0.05; Thread.main.raise Interrupt }
          sleep 0.2
        end
        # The third read returns EOF (the Ctrl-D quit) after the two aborted turns.
        next UI::Editor::EDITOR_RESULT.new(nil, :eof) if reads > 2

        UI::Editor::EDITOR_RESULT.new('go', :submitted)
      end
      [loop_, registry, input_path, errors]
    end

    it 'Ctrl+C during a live turn aborts the turn and keeps the run looping' do
      loop_, registry, input_path, errors = interrupt_loop(:during_turn)

      expect { loop_.run(trap_int: false) }.not_to raise_error

      # The worker's own rescue ends the turn with :error_ctrl + :done, so the
      # drain ends and the loop re-prompts - no main-thread Interrupt, no
      # abort_turn. The turn :done ends the foreground job's TURN, not the job,
      # so it is not finished. The worker SURVIVES the abort and is still alive
      # mid-run; it is the run's ensure (stop_all_workers) that ends it when the
      # Ctrl-D read quits.
      job = registry.foreground_job
      expect(job.worker).not_to be_nil
      expect(job.worker.alive?).to be false
      expect(job.finished?).to be false
      expect(errors).to eq(['Interrupt: Interrupt', 'Interrupt: Interrupt'])
      # read #1 -> turn #1 aborted -> read #2 -> turn #2 aborted -> read #3 Ctrl-D quits.
      expect(input_path).to have_received(:read).exactly(3).times
    end

    # Ctrl+D during a live turn aborts the TURN and the run keeps looping - the
    # same gesture as at the idle read, seen from the turn's side. The note read
    # answered EOF like the idle read does. drain_tick no longer polls stdin:
    # a drain tick's poll used to re-read the submitted line on a busy worker
    # and hot-spin the loop, so the EOF was never seen. The live tick's one
    # read_pending_note? reads the pending Ctrl+D, aborts the turn, reports it, and
    # the run keeps looping.
    it 'Ctrl+D during a live turn aborts the turn and keeps the run looping' do
      registry = JobRegistry.new(logger:)
      registry.add_job(kind: :main)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      errors = []
      commands = Object.new
      def commands.exiting? = false
      commands.define_singleton_method(:report_turn_error) { |_job, error| errors << error }
      input_path = InputPath.new(ui:, logger:)
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:, input_path:, logger:)
      # read_pending_note? only reads for a worker that HAS a harness; the real CLI
      # always builds one, so give the unit loop one too.
      loop_.worker.harness = Object.new
      commands.define_singleton_method(:handle) do |_text|
        loop_.begin_turn(QueuedEvent.build(kind: :compact, job_id: 0, block: -> { sleep 10 }))
        nil
      end
      reads = 0
      allow(input_path).to receive(:read) do
        reads += 1
        # Read #1 submits the turn; read #2 is the live tick's note read, whose
        # stdin holds the Ctrl+D line. The turn is aborted but the job stays
        # live (the unwound round never posts its :done), so the run keeps
        # looping until the run's own exiting? flag ends it.
        reads == 2 ? UI::Editor::EDITOR_RESULT.new(nil, :eof) :
                     UI::Editor::EDITOR_RESULT.new('go', :submitted)
      end
      # The peek says input is waiting while the turn is live: the Ctrl+D line
      # is already typed, and the live tick reads what is pending. The run ends
      # on the commands object's exiting? flag (what /exit sets) so the abort
      # tick does not re-read a stdin that has nothing left.
      allow(input_path).to receive(:pending?) { loop_.turn_busy? }
      allow(commands).to receive(:exiting?) { reads >= 2 }

      expect { loop_.run(trap_int: false) }.not_to raise_error

      job = registry.foreground_job
      # The abort ends the turn, and the unwound round's ensure DOES post its
      # :done (Worker#wait_for_turn_end waits for exactly that). The drain
      # records it, but a foreground job's turn :done ends its TURN, not the job,
      # so it is not finished - the run keeps looping because the LOOP is not
      # the job: the run's ensure (stop_all_workers) ends the worker.
      expect(job.finished?).to be false
      # The abort is REPORTED on the tick that saw it instead of being swallowed
      # by the next drain_tick's catch, and the console says why. The unwound
      # round's own StopSignal :error_ctrl is a control event the drain discards,
      # so the read's reason is the report this path carries.
      expect(errors).to eq(['stdin closed (Ctrl+D)'])
      expect(loop_.ui.stdout.string).to include('[interrupted]')
      # The bracket and indent are the renderer's :ack pattern (#469).
      expect(loop_.ui.stdout.string).to include('  [interrupted]')
      # read #1 submit -> read #2 note EOF aborts the turn; the run then ends.
      expect(reads).to eq(2)
      loop_.worker&.stop
    end

    # #604: a round whose work does not observe StopSignal (blocked below Ruby,
    # in a C call the interpreter cannot interrupt) is STILL live when Worker#abort's
    # grace expires. If abort_turn left it live, the loop read the user's next
    # submit as a steering note into the abandoned turn and the prompt was lost -
    # the "have to prompt twice" report. abort_turn must force-stop the stuck
    # worker so the shown job reads idle and the next submit is a fresh turn.
    it 'force-stops a turn that ignores StopSignal so the next prompt is fresh' do
      registry = JobRegistry.new(logger:)
      registry.add_job(kind: :main)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      commands = Object.new
      def commands.exiting? = false
      def commands.report_turn_error(_job, _error); end
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:,
                                  input_path: InputPath.new(ui:, logger:), logger:)
      worker = loop_.worker
      # Swallow the StopSignal Thread#raise sends, so the round never unwinds -
      # the spec's stand-in for work that cannot be interrupted cooperatively.
      loop_.begin_turn(
        QueuedEvent.build(kind: :compact, job_id: 0, block: -> {
          loop do
            begin
              sleep 0.05
            rescue Interrupt
              sleep 0.05
            end
          end
        }))
      deadline = Time.now + 2
      sleep 0.01 until worker.turn_live? || Time.now > deadline
      expect(worker.turn_live?).to be true

      loop_.abort_turn(registry.foreground_job)

      # Force-stopped and cleared, so the loop no longer treats the shown job as
      # busy: MainLoop#worker rebuilds it and the next submit runs as a turn.
      expect(registry.foreground_job.worker).to be_nil
      expect(loop_.turn_busy?).to be false
    ensure
      registry.jobs.each { |j| j.worker&.stop }
    end
  end

  # A round that asks for a dialog blocks in the WORKER's reply queue. The loop
  # serves the request on the main thread, and the answer must go back on THAT
  # channel: answering through Job#respond delivered it into the job inbox, the
  # worker never woke, and the run sat on the spinner forever with the turn
  # unfinished (the owner's stuck-dialog report).
  describe "MainLoop#handle_request and a live turn's dialog (#286)" do
    def loop_dialog
      Class.new do
        def grant? = true
        def title = 'Allow?'
        def perform_direct(_ui) = 'allow'
        def render_header(_ui) = nil
        def resolve_choice(_res, _ui) = [true, 'allow']
      end.new
    end

    def live_dialog_loop
      registry = JobRegistry.new(logger:)
      registry.add_job(kind: :main)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      commands = Object.new
      def commands.exiting? = false
      def commands.dispatch(_text, **) = :text
      commands.define_singleton_method(:report_turn_error) { |_job, _error| nil }
      input_path = InputPath.new(ui:, logger:)
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:, input_path:, logger:)
      loop_.worker.harness = Object.new
      [loop_, registry, input_path]
    end

    it "answers a live round's request on the worker and the turn resumes" do
      loop_, registry, input_path = live_dialog_loop
      dialog = loop_dialog
      answer = :unset
      commands = loop_.commands
      commands.define_singleton_method(:handle) do |_text|
        loop_.begin_turn(
          QueuedEvent.build(kind: :compact, job_id: 0,
                            block: -> do
                              answer = Worker.current.request(:dialog, dialog: dialog)
                              Worker.current.push_event(type: :text, origin: :task,
                                                        content: 'after dialog')
                            end))
        nil
      end
      reads = 0
      allow(input_path).to receive(:read) do
        reads += 1
        # Read 1 is the prompt; read 2 is the dialog's answer - the mode reads
        # through the ONE input path; read 3 ends the run.
        case reads
        when 1 then UI::Editor::EDITOR_RESULT.new('go', :submitted)
        when 2 then UI::Editor::EDITOR_RESULT.new('1', :submitted)
        else UI::Editor::EDITOR_RESULT.new(nil, :eof)
        end
      end
      allow(input_path).to receive(:pending?) { reads.zero? }

      loop_.run(trap_int: false)

      job = registry.foreground_job
      expect(answer).to eq('allow')
      # The completed turn's :done ends the foreground job's TURN, not the job.
      expect(job.finished?).to be false
      expect(loop_.ui.stdout.string).to include('after dialog')
      loop_.worker&.stop
    end
  end

  # /exit is decided by the command's OWN effect. Reading the exiting? flag only
  # BEFORE the dispatch meant the flag was set too late: the loop printed its
  # separator, re-prompted, and needed a SECOND submit to actually leave.
  describe 'MainLoop#run exit dispatch (#286)' do
    def exit_loop(exiting_after: nil)
      registry = JobRegistry.new(logger:)
      registry.add_job(kind: :main)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      commands = Object.new
      commands.instance_variable_set(:@exiting, false)
      def commands.exiting? = instance_variable_get(:@exiting)
      commands.define_singleton_method(:report_turn_error) { |job, error| [job, error] }
      reads = 0
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:,
                                  input_path: InputPath.new(ui:, logger:), logger:)
      commands.define_singleton_method(:handle) do |_text|
        reads += 1
        if exiting_after.nil? || reads >= exiting_after
          instance_variable_set(:@exiting, true)
        end
        nil
      end
      [loop_, registry, commands]
    end

    it 'leaves on the first /exit submit, without a second read' do
      loop_, _registry, _commands = exit_loop
      input_path = loop_.input_path
      allow(input_path).to receive(:read).and_return(
        UI::Editor::EDITOR_RESULT.new('/exit', :submitted))

      loop_.run(trap_int: false)

      # The exiting? flag is checked after the submit's dispatch, so the tick
      # that dispatched /exit ends the run - no second read.
      expect(input_path).to have_received(:read).once
      # The quit path skips the separator the inline-command branch prints.
      expect(loop_.ui.stdout.string).not_to include('-' * 40)
    end
  end

  # A command that submits a turn (an idle /compact or /retry) posts its round
  # and returns NOTHING - live-ness is the JOB's status. Deciding the drain on
  # handle's return value meant the loop went straight back to the prompt with
  # the round running and nobody reading its events: the round rendered nothing
  # at all, spinner included (issue #286).
  describe 'MainLoop#run drains a turn a command submitted (#286)' do
    def submit_loop
      registry = JobRegistry.new(logger:)
      registry.add_job(kind: :main)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      commands = Object.new
      def commands.exiting? = false
      def commands.report_turn_error(_job, _error); end
      loop_ = MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:,
                                  input_path: InputPath.new(ui:, logger:), logger:)
      commands.define_singleton_method(:handle) do |_text|
        # The command's own route: post the round through the loop, return nil.
        loop_.begin_turn(
          QueuedEvent.build(kind: :compact, job_id: 0, block: -> {
            Worker.current.push_event(type: :text, origin: :task,
                                      content: 'compaction report')
          }))
        nil
      end
      loop_
    end

    it 'drains the round to its output instead of re-prompting past it' do
      loop_ = submit_loop
      input_path = loop_.input_path
      reads = 0
      allow(input_path).to receive(:read) do
        reads += 1
        reads > 1 ? UI::Editor::EDITOR_RESULT.new(nil, :eof) :
                    UI::Editor::EDITOR_RESULT.new('/compact', :submitted)
      end

      loop_.run(trap_int: false)

      expect(loop_.ui.stdout.string).to include('compaction report')
      # One submit, and the drain ended before the read that found no more input.
      expect(reads).to eq(2)
    end

    it 'marks the job live the moment the round is posted' do
      loop_ = submit_loop
      job = loop_.shown_job
      loop_.begin_turn(QueuedEvent.build(kind: :compact, job_id: 0, block: -> { sleep 0.2 }))

      expect(job.running?).to be true
      loop_.worker.stop
    end
  end

  # The run is ALWAYS in spinner mode and has ONE input path (owner rule, issue
  # #286): #run is a tick (drain, input, status line) with no idle branch, and
  # the idle read is peek-gated wherever the peek is trustworthy so the loop
  # never blocks on stdin.
  describe 'MainLoop#run is one tick in always-spinner mode (#286)' do
    def tick_sink
      Class.new(StringIO) do
        def winsize
          [24, 80]
        end
        def tty?
          true
        end
      end.new
    end

    def tick_frames(stdout)
      stdout.string.scan(/\r\e\[2K/).size
    end

    def tick_loop(stdin)
      registry = JobRegistry.new(logger:)
      registry.add_job(kind: :main)
      ui = UI::Console.new(stdout: tick_sink, stdin: stdin)
      commands = Object.new
      def commands.exiting? = false
      def commands.report_turn_error(_job, _error); end
      MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands:,
                          input_path: InputPath.new(ui:, logger:), logger:)
    end

    # A stdin that answers the peek (a raw-held tty, or a test double): the tick
    # must NOT read it while nothing is pending, so run_tick returns without
    # touching the editor. A modal read here would hang the tick forever.
    it 'an idle tick with nothing pending takes no input and draws the idle line' do
      stdin = StringIO.new
      def stdin.input_pending?
        false
      end
      loop_ = tick_loop(stdin)
      allow(loop_.input_path).to receive(:read).and_call_original

      eof = loop_.run_tick([])

      expect(eof).to be false
      expect(loop_.input_path).not_to have_received(:read)
      # Always spinner mode: an idle foreground still gets a frame, and it says so.
      expect(tick_frames(loop_.ui.stdout)).to eq(1)
      line = loop_.visible_spinner&.frame_line
      # The idle frame IS the prompt line: the modeline text, no "..." decoration,
      # no animation glyph and no turn clock.
      expect(line).to start_with(MainLoop::IDLE_SPINNER_GLYPH)
      expect(line).to include(loop_.modeline_text.rstrip)
      expect(line).not_to include('...')
      expect(line).not_to match(/\d+s/)
      expect(line).to include('[job 0 main]')
      loop_.worker&.stop
    end

    # On a host whose stdin cannot answer the peek (a cooked console, where the
    # raw hold is refused) the idle read stays modal: the prompt must still arrive.
    it 'an idle tick reads when the stdin cannot answer the peek' do
      loop_ = tick_loop(StringIO.new("hello\n"))
      handled = []
      loop_.commands.define_singleton_method(:handle) { |text| handled << text }

      expect(loop_.idle_read_peek_gated?).to be false
      eof = loop_.run_tick([])

      expect(eof).to be false
      # The line was READ and dispatched, not left in the buffer.
      expect(handled).to eq(['hello'])
      # The prompt line the user types into is printed before the read.
      expect(loop_.ui.stdout.string).to include("#{loop_.modeline_text}\n")
      loop_.worker&.stop
    end


    # The status line is the tick's LAST act: printed output of a finished turn
    # is never followed by a spinner frame overwriting it.
    it 'the status line is drawn after the turn output, one frame per tick' do
      loop_ = tick_loop(StringIO.new)
      loop_.begin_turn(QueuedEvent.build(kind: :compact, job_id: 0, block: -> {
        Worker.current.push_event(type: :text, origin: :task, content: 'report line')
      }))

      error = []
      # The drain ends on the round's own :done, and the tick reports it; the
      # status line is still the tick's last act.
      loop_.run_tick(error) while loop_.shown_job.running?

      out = loop_.ui.stdout.string
      expect(out).to include('report line')
      expect(out.index('report line')).to be < out.rindex("\r\e[2K")
      loop_.worker&.stop
    end

    # The idle line names the background work, which is the point of an always-on
    # line: the user sees a job they are not watching.
    it 'the idle line reports the jobs working in the background' do
      stdin = StringIO.new
      def stdin.input_pending?
        false
      end
      loop_ = tick_loop(stdin)
      background = loop_.registry.add_job(kind: :command, requested_by: loop_.shown_job)
      background.mark_running

      loop_.run_tick([])

      expect(loop_.visible_spinner&.frame_line).to include('1 background job(s) working')
      loop_.worker&.stop
    end

    # A background job blocked on a dialog the user has not answered is flagged
    # on the idle line too, so a sub-agent's ask is visible instead of silent.
    # It is the action-needed marker that says so now (#753), not a plain clause
    # of the message: the marker is loud and survives a narrow terminal.
    it 'the idle line flags a background job waiting on a dialog' do
      stdin = StringIO.new
      def stdin.input_pending?
        false
      end
      loop_ = tick_loop(stdin)
      background = loop_.registry.add_job(kind: :command, requested_by: loop_.shown_job)
      background.mark_awaiting(true, kind: :dialog)

      loop_.run_tick([])

      expect(loop_.visible_spinner&.frame_line).to include('1 dialog needs input')
      loop_.worker&.stop
    end
    # The stuck-running repair (the e63caae8 report): the drain saw the shown
    # job's round end but the job still claims :running with no live worker
    # round behind it. The tick repairs the claim instead of draining a turn
    # nothing can end: the next prompt is a prompt, not a phantom note.
    it 'a tick repairs a stale :running claim on the shown job' do
      stdin = StringIO.new
      def stdin.input_pending?
        false
      end
      loop_ = tick_loop(stdin)
      shown = loop_.shown_job
      worker = loop_.worker
      shown.mark_running

      loop_.run_tick([])

      expect(shown.running?).to be false
      expect(shown.status).to eq(:pending)
      # The loop now reads as idle: the next submit is a prompt, not a note.
      expect(loop_.turn_busy?).to be false
      worker.stop
    end

    # A worker still inside its round is NOT stale: :done lands in the round's
    # ensure before @turn_live clears, so a running round is never repaired
    # out from under the loop.
    it 'leaves the claim alone while the shown worker is inside its round' do
      loop_ = tick_loop(StringIO.new)
      loop_.begin_turn(QueuedEvent.build(kind: :compact, job_id: 0, block: -> { sleep 0.4 }))

      loop_.run_tick([])

      expect(loop_.shown_job.running?).to be true
      expect(loop_.turn_busy?).to be true
      deadline = Time.now + 5
      sleep 0.05 while loop_.shown_job.running? && Time.now < deadline
      loop_.worker&.stop
    end

    # The owner's follow-up report: the repair must not RESURRECT a finished
    # job. A finished job is not :running, so the repair never touches it -
    # reopen belongs to mark_running, when a round actually starts on it.
    it 'a tick never re-opens a finished shown job' do
      loop_ = tick_loop(StringIO.new)
      shown = loop_.shown_job
      shown.finish

      loop_.run_tick([])

      expect(shown.status).to eq(:finished)
      loop_.worker&.stop
    end

  end

  # The run's save heartbeat: the tick posts a :save ask onto every job's own
  # queue at a fixed cadence. The main thread only posts; each job's worker
  # performs the write (worker_spec covers the write itself).
  describe 'the save heartbeat (issue #286)' do
    def beat_loop(system_saver: LoopBeatSaver.new, settings: nil)
      registry = JobRegistry.new(logger:)
      main = registry.add_job(kind: :main)
      main.attach_harness(Object.new)
      background = registry.add_job(kind: :command, requested_by: main)
      background.attach_harness(Object.new)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      loop_ = MainLoop.new(system_saver:, registry:, ui:, commands: Object.new,
                                  input_path: InputPath.new(ui:, logger:),
                                  settings:, logger:)
      [loop_, main, background]
    end

    # A heartbeat ask is only useful to a job a live worker will READ, so the
    # specs start the job's own worker the way the loop does.
    def registry_worker(loop_, job)
      loop_.registry.worker_for(job)
    end

    def posted_save?(job)
      job.event_queue.admit_arrived
      event = job.event_queue.peek_processable(accepted_kinds: [:save])
      !event.nil? && event.kind == :save
    end

    it 'posts one :save on every job queue once the interval has passed' do
      loop_, main, background = beat_loop
      main.worker     = registry_worker(loop_, main)
      background.worker = registry_worker(loop_, background)
      loop_.instance_variable_set(:@next_save_beat, 0)

      loop_.post_save_beat

      expect(posted_save?(main)).to be true
      expect(posted_save?(background)).to be true
      loop_.post_save_beat
      expect(main.event_queue.staged_size + (main.event_queue.inbox_empty? ? 0 : 1)).to eq(1)
    ensure
      loop_&.stop_all_workers
    end

    it 'takes no action before the interval has passed' do
      loop_, main, = beat_loop

      loop_.post_save_beat

      expect(posted_save?(main)).to be false
    end

    # A restored or stopped job has NO worker to read its queue. Asking it
    # posted events nothing ever consumed - they piled up every interval.
    it 'asks no job that has no live worker to take the ask' do
      loop_, main, background = beat_loop
      main.worker = registry_worker(loop_, main)
      loop_.instance_variable_set(:@next_save_beat, 0)

      loop_.post_save_beat

      expect(posted_save?(main)).to be true
      expect(background.event_queue.inbox_empty?).to be(true)
    ensure
      loop_&.stop_all_workers
    end

    # A finished one-off keeps a PARKED-BUT-ALIVE worker until the retention
    # trim retires it, so the liveness guard alone never excludes it and the
    # heartbeat re-saved its now-static chain every beat forever (#665). The
    # exit save writes a finished job regardless, so the beat must skip it while
    # a live job on the same roster is still asked.
    it 'asks no finished job whose parked worker is still alive (#665)' do
      loop_, main, background = beat_loop
      main.worker       = registry_worker(loop_, main)
      background.worker = registry_worker(loop_, background)
      background.finish # finished, but its worker thread stays alive until trim
      expect(background.finished?).to be true
      expect(background.worker.alive?).to be true
      loop_.instance_variable_set(:@next_save_beat, 0)

      loop_.post_save_beat

      expect(posted_save?(main)).to be true
      expect(posted_save?(background)).to be false
    ensure
      loop_&.stop_all_workers
    end

    # The beat's OTHER half (#725): the system record (system.json, each job.json,
    # each replay.json) is main's alone to write - no job can persist it for
    # itself - and until now only the exit save or an explicit /save wrote it. A
    # fatal crash therefore lost every job started since the last of those.
    it 'writes the system half on the beat that asks the jobs' do
      saver = LoopBeatSaver.new
      loop_, main, = beat_loop(system_saver: saver)
      main.worker = registry_worker(loop_, main)
      loop_.instance_variable_set(:@next_save_beat, 0)

      loop_.post_save_beat

      expect(posted_save?(main)).to be true
      expect(saver.calls).to eq(1)
    ensure
      loop_&.stop_all_workers
    end

    # --no-auto-save (or 'auto_save: false') stops the periodic writing, this
    # write included; the asks stay, since the worker-side gates own those.
    it 'writes no system half when auto-save is off, and still asks the jobs' do
      saver = LoopBeatSaver.new
      loop_, main, = beat_loop(system_saver: saver,
                               settings: SystemSettings.from_options({ auto_save: false }))
      main.worker = registry_worker(loop_, main)
      loop_.instance_variable_set(:@next_save_beat, 0)

      loop_.post_save_beat

      expect(posted_save?(main)).to be true
      expect(saver.calls).to eq(0)
    ensure
      loop_&.stop_all_workers
    end

    # A beat that fails must not end the run: the chains went out on their own
    # asks and the next beat retries.
    it 'a failing system write is logged, not raised into the tick' do
      loop_, = beat_loop(system_saver: Object.new)
      loop_.instance_variable_set(:@next_save_beat, 0)

      expect { loop_.post_save_beat }.not_to raise_error
    ensure
      loop_&.stop_all_workers
    end
  end

  # issue #671: a session left mid-turn - a round that failed (a lost LLM
  # connection), an interrupted turn, a resumed job saved as interrupted - is
  # replayable with /retry. The idle line names it so the user sees the retry is
  # possible instead of trying /retry blind. The predicate is the one /retry
  # itself gates on (Session#pending?), and it shows on the idle line only.
  describe 'idle line retry indicator (issue #671)' do
    def modeline_harness(pending)
      session = Object.new
      session.define_singleton_method(:pending?) { pending }
      manager = Object.new
      manager.define_singleton_method(:active_profile_name) { 'm' }
      overrides = Object.new
      overrides.define_singleton_method(:reasoning_effort_display) { nil }
      manager.define_singleton_method(:param_overrides) { overrides }
      settings = Object.new
      settings.define_singleton_method(:command_mode_label) { nil }
      settings.define_singleton_method(:stream_mode_label) { nil }
      h = Object.new
      h.define_singleton_method(:session_manager) { manager }
      h.define_singleton_method(:settings) { settings }
      h.define_singleton_method(:plan_mode_label) { nil }
      h.define_singleton_method(:session) { session }
      h.define_singleton_method(:context_indicator) { nil }
      h
    end

    def loop_with_pending_shown(pending, status: nil)
      registry = JobRegistry.new(logger:)
      job = registry.add_job(kind: :main, harness: modeline_harness(pending))
      job.finish(nil) if status == :finished
      job.mark_running if status == :running
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands: Object.new,
                          input_path: InputPath.new(ui:, logger:), logger:)
    end

    def shown_job(pending, status: nil)
      loop_with_pending_shown(pending, status:).send(:shown_job)
    end

    it 'retry_badge flags a session left mid-turn' do
      expect(described_class.retry_badge(shown_job(true))).to eq('[retry?]')
    end

    it 'retry_badge is nil when the session ends on an answered reply' do
      expect(described_class.retry_badge(shown_job(false))).to be_nil
    end

    it 'retry_badge is nil with no session at all' do
      expect(described_class.retry_badge(nil)).to be_nil
    end

    it 'the idle modeline carries the retry hint when a retry is possible' do
      expect(loop_with_pending_shown(true).modeline_text).to include('[retry?]')
    end

    it 'the idle modeline omits it when nothing is left to retry' do
      expect(loop_with_pending_shown(false).modeline_text).not_to include('[retry?]')
    end

    # issue #751: the hint used to read the session alone, so it promised a
    # retry the command refuses - a mid-round job's in-flight request owns the
    # chain, and a finished job already delivered.
    it 'the idle modeline omits it for a mid-round job with an unanswered chain' do
      expect(loop_with_pending_shown(true, status: :running).modeline_text)
        .not_to include('[retry?]')
    end

    it 'the idle modeline omits it for a finished job with an unanswered chain' do
      expect(loop_with_pending_shown(true, status: :finished).modeline_text)
        .not_to include('[retry?]')
    end
  end

  # issue #680: the marker next to the shown job's id names how many OTHER
  # live agents the run has - every registry job that is not the shown one
  # and not finished (working peers, idle open conversable peers, /jobs
  # additions). A finished one-off researcher stops counting; the marker is
  # absent at zero. Re-read every frame, like the posture tags.
  describe 'the other-agents marker in the spinner (issue #680)' do
    def peer_registry(*others)
      registry = JobRegistry.new(logger:)
      main = registry.add_job(kind: :main)
      others.each { |kind| registry.add_job(kind:, requested_by: main) }
      [registry, main]
    end

    def peer_loop(registry)
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
      MainLoop.new(system_saver: LoopBeatSaver.new, registry:, ui:, commands: Object.new,
                          input_path: InputPath.new(ui:, logger:), logger:)
    end

    it 'job_tag carries +N inside the brackets and nothing at zero' do
      _, main = peer_registry
      expect(described_class.job_tag(main, peers: 2)).to eq('[job 0 main +2]')
      expect(described_class.job_tag(main)).to eq('[job 0 main]')
    end

    it 'turn_badge carries the marker through to the spinner' do
      _, main = peer_registry
      expect(described_class.turn_badge(job: main, peers: 1)).to eq('[job 0 main +1]')
    end

    it 'active_agent_count counts every live job but no finished one' do
      registry, _main = peer_registry(:sub_agent, :sub_agent, :command)
      registry.job(2).finish
      loop_ = peer_loop(registry)

      expect(loop_.active_agent_count).to eq(2)
    end

    it 'the live badge re-reads the count every frame' do
      registry, main = peer_registry
      loop_ = peer_loop(registry)
      loop_.ensure_spinner_running
      badge = loop_.visible_spinner.badge

      expect(badge.call).to eq('[job 0 main]')
      peer = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      expect(badge.call).to eq('[job 0 main +1]')
      peer.finish
      expect(badge.call).to eq('[job 0 main]')
      loop_.clear_spinner
    end

    it 'the idle modeline carries the marker too' do
      registry, _main = peer_registry(:sub_agent)
      expect(peer_loop(registry).modeline_text).to include('[job 0 main +1]')
    end
  end

  # Issue #753: a dialog waiting on a person has to be UNMISSABLE. The field
  # report was a sub-agent parked on an access-gate grant dialog while its
  # parent's turn looked perfectly normal, so the marker keys on outstanding
  # DIALOGS and rides on a segment of its own - not on the trailing plain-text
  # badge that was easy to miss.
  describe 'the action-needed marker (issue #753)' do
    # The window the marker owns: a job has posted its ask (Worker#request has
    # raised the flag) and the loop has not taken the request off the inbox yet,
    # so the status line is still the turn's - and a dialog that is already
    # outstanding must not be invisible for even that long.
    it 'flags a dialog that has not reached the input path yet' do
      loop_, background = dialog_loop
      background.mark_awaiting(true, kind: :dialog)
      loop_.ensure_spinner_running

      frame = loop_.visible_spinner.frame_line

      expect(frame).to include('! 1 dialog needs input')
      expect(frame).to include('(/dialog)')
      expect(frame).to include(UI::Spinner::ALERT_FRAMES[0])
    end

    it 'names the count in the plural when more than one dialog waits' do
      loop_, background = dialog_loop
      other = loop_.registry.add_job(kind: :sub_agent, requested_by: loop_.shown_job)
      background.mark_awaiting(true, kind: :dialog)
      other.mark_awaiting(true, kind: :dialog)
      loop_.ensure_spinner_running

      expect(loop_.visible_spinner.frame_line).to include('! 2 dialogs need input')
    end

    # The issue's "Keying" rule: the marker is about a HUMAN's answer, so an
    # await of another kind must not raise it.
    it 'stays quiet for an await that is not a dialog' do
      loop_, background = dialog_loop
      background.mark_awaiting(true, kind: :consent)
      loop_.ensure_spinner_running

      expect(loop_.visible_spinner.frame_line).not_to include('need input')
    end

    it 'counts every job blocked on a dialog, less the one already on screen' do
      loop_, background = dialog_loop
      other = loop_.registry.add_job(kind: :sub_agent, requested_by: loop_.shown_job)
      [loop_.shown_job, background, other].each do |job|
        job.mark_awaiting(true, kind: :dialog)
      end

      expect(loop_.outstanding_dialog_count).to eq(3)

      loop_.start_dialog(background.id, dialog_double('first'))
      expect(loop_.outstanding_dialog_count).to eq(2)
    end

    # The dialog frame NAMES the dialog it is serving, so the marker would only
    # repeat what is on screen; the count it would carry stays on the badge.
    it 'keeps the marker off the dialog frame' do
      loop_, background = dialog_loop
      loop_.handle_request({ type: :__request__, kind: :dialog, job: background.id,
                             dialog: dialog_double('first') })
      loop_.handle_request({ type: :__request__, kind: :dialog, job: background.id,
                             dialog: dialog_double('second') })

      loop_.render_status_line(false)
      frame = loop_.visible_spinner.frame_line

      expect(frame).to include('[1 dialog(s) waiting]')
      expect(frame).not_to include('need input')
    end

    it 'paints the marker with the palette dialog-alert role' do
      palette = UI::Palette.fetch('default')
      ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new, palette:)
      loop_ = spec_loop(ui:)
      loop_.shown_job.mark_awaiting(true, kind: :dialog)

      expect(loop_.action_needed_alert)
        .to eq(palette.paint(:dialog_alert, '! 1 dialog needs input (/dialog)'))
    end

    # A sink with no palette paints nothing (--no-color, a plain console): the
    # marker stays loud in TEXT, which is all such a terminal can carry.
    it 'leaves the marker unpainted when the sink paints nothing' do
      loop_ = spec_loop
      loop_.shown_job.mark_awaiting(true, kind: :dialog)

      expect(loop_.action_needed_alert).to eq('! 1 dialog needs input (/dialog)')
    end

    it 'has no marker at all when nothing waits' do
      loop_ = spec_loop

      expect(loop_.action_needed_alert).to be_nil
      expect(loop_.outstanding_dialog_count).to be_zero
    end

    # Under ONE queue there is no "asks waiting, nothing presented" state left
    # to serve from: the head is always the ask on screen, so an interrupt that
    # drops it hands the screen to the next ask AT ONCE (#778).
    it 'an interrupted dialog hands the screen to the next ask at once' do
      loop_, background = dialog_loop
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: loop_.shown_job.id,
          dialog: dialog_double('first') }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('second') }
      )

      loop_.abort_turn(loop_.shown_job)

      expect(served_dialog(loop_)[:job_id]).to eq(background.id)
      expect(loop_.ui.stdout.string).to include('needs your input')
    end

    # The queue is WALKED, not numbered: a number re-numbered the whole queue
    # every time it was used (#778). "next" sends the dialog on screen to the
    # BACK and the next one takes the head, and the queue is a circle.
    it 'next walks the queue round and round' do
      loop_, background = dialog_loop
      other = loop_.registry.add_job(kind: :sub_agent, requested_by: loop_.shown_job)
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: loop_.shown_job.id,
          dialog: dialog_double('first') }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('second') }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: other.id,
          dialog: dialog_double('third') }
      )

      loop_.rotate_dialog(1)
      expect(served_dialog(loop_)[:job_id]).to eq(background.id)

      loop_.rotate_dialog(1)
      expect(served_dialog(loop_)[:job_id]).to eq(other.id)

      # Round again: the queue wraps, it does not run out of asks.
      loop_.rotate_dialog(1)
      expect(served_dialog(loop_)[:job_id]).to eq(loop_.shown_job.id)
    end

    it 'prev walks the queue the other way' do
      loop_, background = dialog_loop
      other = loop_.registry.add_job(kind: :sub_agent, requested_by: loop_.shown_job)
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: loop_.shown_job.id,
          dialog: dialog_double('first') }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('second') }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: other.id,
          dialog: dialog_double('third') }
      )

      loop_.rotate_dialog(-1)
      expect(served_dialog(loop_)[:job_id]).to eq(other.id)
    end

    # Walking keeps what the dialog on screen had: the one that moves to the
    # back keeps its place AND its draft, so nothing typed is lost (#778).
    it 'walking the queue keeps the draft of the dialog it displaced' do
      loop_, background = dialog_loop
      other = loop_.registry.add_job(kind: :sub_agent, requested_by: loop_.shown_job)
      allow(loop_.input_path).to receive(:read) do
        UI::Editor::EDITOR_RESULT.new('half typed', :edited, 'edited with vim')
      end
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('first') }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: other.id,
          dialog: dialog_double('second') }
      )
      loop_.send(:service_active_dialog) # the round-trip leaves the draft
      expect(served_dialog(loop_)[:draft]).to eq('half typed')

      loop_.rotate_dialog(1)

      expect(served_dialog(loop_)[:job_id]).to eq(other.id)
      expect(dialog_queue(loop_).last[:draft]).to eq('half typed')
      expect(loop_.dialog_spinner_badge).to eq('[1 dialog(s) waiting]')
    end

    it 'walking the queue does nothing when only one dialog is open' do
      loop_, background = dialog_loop
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('only') }
      )

      expect(loop_.rotate_dialog(1)).to be_nil
      expect(served_dialog(loop_)[:job_id]).to eq(background.id)
    end

    # The list says what each held ask IS, not only who asked: a bare job tag
    # does not tell the user whether they can answer it.
    it '/dialog lists the held dialogs by job and by title' do
      loop_, background = dialog_loop
      held = dialog_double('second')
      held.define_singleton_method(:title) { "Which file?\nand a second line" }
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('first') }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id, dialog: held }
      )

      loop_.redraw_dialog

      expect(loop_.ui.stdout.string).to include('[job 1 command] Which file?')
    end

    # The peek gate holds the loop in SPINNER mode while a dialog waits: nothing
    # is read until a keypress lands, so the foreground keeps printing while the
    # user looks for the ask. An explicit /dialog forces the edit mode instead -
    # the dialog becomes the line they type into, and the console stops.
    it '/dialog enters the editor instead of waiting for a keypress' do
      loop_, background = peek_gated_dialog_loop
      reads = 0
      allow(loop_.input_path).to receive(:read) do
        reads += 1
        UI::Editor::EDITOR_RESULT.new('1', :submitted)
      end
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('confirmed') }
      )

      # An automatic escalation stays non-blocking (#639): the gate holds.
      loop_.send(:service_active_dialog)
      expect(reads).to be_zero

      loop_.redraw_dialog
      loop_.send(:service_active_dialog)

      expect(reads).to eq(1)
      expect(background.take_value(0)).to eq('confirmed')
      # The request is spent: the next tick is back behind the gate.
      expect(loop_.dialog_read_requested?).to be false
    end

    # Walking to a WAITING ask is the same gesture: it lands in the editor at
    # once, not behind another keypress.
    it 'walking to an ask enters the editor for the dialog it served' do
      loop_, background = peek_gated_dialog_loop
      other = loop_.registry.add_job(kind: :sub_agent, requested_by: loop_.shown_job)
      reads = 0
      allow(loop_.input_path).to receive(:read) do
        reads += 1
        UI::Editor::EDITOR_RESULT.new('1', :cancelled)
      end
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('open') }
      )
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: other.id,
          dialog: dialog_double('held') }
      )

      loop_.rotate_dialog(1)
      loop_.send(:service_active_dialog)

      expect(reads).to eq(1)
    end

    # The owner's field report: the foreground printed BETWEEN the dialog's
    # header and the editor's prompt, so the ask the user came to read was pushed
    # off the screen by output about something else. The forcing tick hands the
    # line straight to the dialog and drains nothing.
    it 'the tick that hands the line to a dialog drains nothing' do
      loop_, background = peek_gated_dialog_loop
      stub_dialog_input(loop_)
      loop_.handle_request(
        { type: :__request__, kind: :dialog, job: background.id,
          dialog: dialog_double('confirmed') }
      )
      loop_.shown_job.push_event(type: :text, origin: :task, content: 'foreground')

      loop_.redraw_dialog
      expect(loop_).not_to receive(:drain_tick)
      loop_.run_tick([])

      expect(loop_.shown_job.buffer.tail.map(&:content)).not_to include('foreground')
    end

    it '/dialog with no dialog open asks for no read' do
      loop_, = peek_gated_dialog_loop

      loop_.send(:request_dialog_read)

      expect(loop_.dialog_read_requested?).to be false
    end
  end

  # issue #772: a dialog the model asked and never got an answer to is still in
  # the saved chain, so a resume rebuilds it and puts it back on screen. There is
  # no worker waiting on the answer, so the answer is WRITTEN INTO THE CHAIN and
  # the job's round is posted again.
  describe 'a dialog a resume rebuilt from the chain (issue #772)' do
    # The shown (foreground) job, carrying a chain the spec fills in.
    def resumed_shown_loop
      loop_, = dialog_loop
      main = loop_.shown_job
      session = instance_double(Session)
      allow(session).to receive(:close_unanswered_calls)
      allow(main).to receive(:harness)
                       .and_return(instance_double(Harness, session:))
      [loop_, main, session, loop_.instance_variable_get(:@commands)]
    end

    it 'puts the rebuilt ask on screen, marked as a resume' do
      loop_, main, = resumed_shown_loop
      dialog = dialog_double(:a)
      ask = { job: main, dialog:, call_id: 't1' }

      loop_.send(:queue_resumed_asks, [ask])

      expect(served_dialog(loop_)).to eq(job_id: main.id, dialog:, draft: nil,
                                                read_now: false, resumed: ask)
    end

    it 'writes the answer into the chain and re-posts the job round' do
      loop_, main, session, commands = resumed_shown_loop
      allow(commands).to receive(:submit_turn)
      loop_.send(:queue_resumed_asks, [{ job: main, dialog: dialog_double(:a),
                                         call_id: 't1' }])

      loop_.send(:finish_dialog, main.id, :a)

      expect(session).to have_received(:close_unanswered_calls).with(
        call_id: 't1', answer: 'selected: :a',
        skipped: MainLoop::RESUMED_CALL_SKIPPED)
      expect(commands).to have_received(:submit_turn)
        .with(kind: :retry, job_id: main.id, block: kind_of(Proc))
    end

    it 'drops a resumed ask whose job has no chain to write into' do
      loop_, main, = resumed_shown_loop
      commands = loop_.instance_variable_get(:@commands)
      allow(commands).to receive(:submit_turn)
      allow(main).to receive(:harness).and_return(nil)
      loop_.send(:queue_resumed_asks, [{ job: main, dialog: dialog_double(:a),
                                         call_id: 't1' }])

      loop_.send(:finish_dialog, main.id, :a)

      expect(commands).not_to have_received(:submit_turn)
      expect(dialog_queue(loop_)).to be_empty
    end

    it 'does not replay the asking job output a second time' do
      loop_, background = dialog_loop
      allow(loop_).to receive(:render_sub_agent_context)

      loop_.send(:queue_resumed_asks,
                 [{ job: background, dialog: dialog_double(:a), call_id: 't1' }])

      expect(loop_).not_to have_received(:render_sub_agent_context)
    end

    # The scan the loop runs before its first tick: the REGISTRY is the source,
    # so no caller hands the loop a list of asks and no caller has to know what
    # a dialog is (#772 - the CLI owns neither).
    describe 'the scan over the registry' do
      def dialog_arguments
        '{"title":"Pick one","options":[{"title":"A","value":"a"}]}'
      end

      # A job carrying a REAL chain, the way a resume hands it back: the harness
      # stand-in only has to answer #session.
      def chain_for(job)
        session = Session.new('system prompt', file_cache: SessionFileCache.new)
        harness = Object.new
        harness.define_singleton_method(:session) { session }
        job.attach_harness(harness)
        session
      end

      def ask_dialog(session, arguments: dialog_arguments)
        session.add_user('do the thing')
        session.add_assistant_message(
          { role: 'assistant', content: nil,
            tool_calls: [{ id: 't1',
                           function: { name: 'ui.dialog', arguments: } }] }
        )
      end

      it 'puts the ask a saved chain is still waiting on back on screen' do
        loop_ = dialog_loop.first
        ask_dialog(chain_for(loop_.shown_job))

        loop_.send(:resume_pending_dialogs)

        served = served_dialog(loop_)
        expect(served[:job_id]).to eq(loop_.shown_job.id)
        expect(served[:resumed][:call_id]).to eq('t1')
        expect(served[:dialog].title).to eq('Pick one')
      end

      it 'queues nothing when the chain holds no unanswered call' do
        loop_ = dialog_loop.first
        chain_for(loop_.shown_job).add_user('do the thing')

        loop_.send(:resume_pending_dialogs)

        expect(dialog_queue(loop_)).to be_empty
      end

      it 'queues nothing when the call arguments are not a question' do
        loop_ = dialog_loop.first
        ask_dialog(chain_for(loop_.shown_job), arguments: 'not json')

        loop_.send(:resume_pending_dialogs)

        expect(dialog_queue(loop_)).to be_empty
      end
    end
  end
end
