# frozen_string_literal: true

require "io/console"
require_relative "job"
require_relative "input_path"
require_relative "output_buffer"
require_relative "ui/renderer"
require_relative "ui/editor"
require_relative "ui/spinner"
require_relative "error_text"
require_relative "harness_error"
require_relative "event_queue"
require_relative "queued_event"

# Task: runs the turn block on a background thread and owns ALL console I/O
# for it (single-thread I/O rule); design and protocol: doc/task_design.md
class Task
  DEFAULT_SPINNER_MESSAGE = "Working"

  # Raised INTO the worker thread to unwind a live round (the :stop rule);
  # service_turn rescues it like an Interrupt.
  StopSignal = Class.new(Interrupt)

  DEFAULT_POLL_TIMEOUT = 0.1

  # Grace #stop gives the task thread before killing it.
  DEFAULT_STOP_JOIN_TIMEOUT = 0.5

  # Raised by the drain loop when the note editor saw EOF (Ctrl-D inside it
  # while editing a mid-turn note): aborts the turn like Ctrl+C.
  class NoteAbort < StandardError; end

  # Event types the drain loop treats as control flow (never stored or rendered).
  CONTROL_EVENTS = %i[error_ctrl __request__].freeze

  attr_reader :thread, :buffer, :ui, :renderer, :job, :registry, :input_path
  # The job's event queue (QueuedEvent items); see #start.
  attr_reader :event_queue

  # Set by #run from the harness's configured palette; the constructor's own
  # renderer colors nothing, which is what a Task without a harness needs.
  attr_writer :renderer

  attr_accessor :note_editor
  attr_accessor :harness

  attr_accessor :block

  # A task built for a job reads the registry's ONE outbox queue; its own
  # EventQueue is the worker's inbox (see #start).
  def initialize(registry:, job:, input_path: nil, &block)
    @block   = block

    # #request answers come back on the SEPARATE @pending_reply, so a steering
    # note (which the registry routes into the job's inbox) can never be mistaken
    # for a dialog answer.

    # live request's reply channel (one at a time)
    @pending_reply = nil
    @registry = registry
    @job = job

    # The task uses the job's buffer: the run record belongs to the job's
    # registry. The drain loop is the single writer; the task thread never touches it.
    @buffer = job.buffer

    # The drain loop asks the renderer for patterns/colors; #run replaces it with
    # the harness's configured palette, so this one colors nothing.
    @renderer  = UI::Renderer.new
    @spinner = nil
    @thread  = nil
    @ui = nil # set by Task.run before start

    # true while perform_direct is on stdin
    @dialog_open = false

    @note_editor = nil
    @input_path = input_path

    # turn clock, set by #start
    @started_at = nil

    # true only while THIS worker's round is running
    @turn_live = false

    # this worker's round pushed its :done
    @turn_done = false

    @harness = nil

    # the worker's own Thread#raise slot (see #signal_worker); nil once the
    # worker has taken the signal
    @pending_signal = nil

    # The job's event queue: the worker loop admits QueuedEvents from it.
    @event_queue  = EventQueue.new
  end

  attr_writer :ui

  # While true, store_and_render must not clear output lines: a Choice
  # prompt on stdin would vanish with them.
  def dialog_open?
    @dialog_open
  end

  # True while the poll loop is in the edit state (the user is typing).
  def edit_state?
    input_path&.edit_state?
  end

  attr_accessor :note_draft

  # -- Lifecycle ---------------------------------------------------------------

  # Spawn this job's worker thread and keep it running for the job's whole life
  # (owner design, issue #286 step 4). An idle worker is simply a thread pending
  # in the pop, polling its EventQueue - there is no park state, no revive and
  # no kill-and-respawn. The task reference is published on Thread.current so
  # nested code finds it via `Task.current`. No buffer reference is exposed to
  # task code - the buffer is runner-side only.
  #
  # The loop admits QueuedEvents and dispatches them by kind: :prompt runs a
  # turn, :note fills the mailbox (the live turn folds it at its request
  # boundary), :compact/:retry run as mini-turns inside a live turn, :stop
  # unwinds a live turn and the loop CONTINUES, :shutdown ends the loop. A turn
  # ends with a :done event; the thread ends only on :shutdown.
  def start
    raise HarnessError, "task for job #{@job.id} already has a worker" if @thread&.alive?

    # A worker built WITH a block has its turn in hand NOW, so the turn clock
    # starts here (synchronously) - the caller may read elapsed_label before the
    # worker thread reaches service_turn. A worker woken by a :prompt event
    # starts its clock in service_turn, per turn.
    @started_at = Time.now if @block
    @job.worker = self
    @thread = Thread.new do
      Thread.current[:harness_task] = self
      Thread.current.name = "job-#{@job.id}"
      # A worker killed or StopSignal-raised out of its loop is the designed
      # end of a force-stop, not a bug to print.
      Thread.current.report_on_exception = false
      begin
        service_turn(@block) if @block
      rescue StopSignal
        @pending_signal = nil
      end
      loop do
        # The pop IS the idle state: an empty inbox blocks here, so a round
        # posted while the worker idled is admitted by THIS step and dispatched.
        event = event_queue.admit_next
        break if dispatch(event) == :shutdown
      end
      @thread = nil
    end
    self
  end

  def submit_prompt(text)
    event_queue.post(QueuedEvent.build(kind: :prompt, job_id: @job.id, payload: text))
    self
  end

  def submit_block(kind:, block:)
    event_queue.post(QueuedEvent.build(kind:, job_id: @job.id, block:))
    self
  end

  def dispatch(event)
    return :park if event.nil?

    event_queue.dispatch(event)

    # A round is refused only while THIS worker's own round is live; the live
    # turn's request boundary is where a second round lands. The job can read
    # :running because the drain has not read this round's :done yet - that is
    # an idle worker, not a live turn.
    return :park if @job.running? && @turn_live

    case event.kind
    when :shutdown
      :shutdown
    when :stop
      # An abort's :stop reaches a worker that is not in a live round: nothing
      # to unwind, and the work staged before it is dead (the :stop rule). The
      # loop keeps running.
      event_queue.discard_up_to(:stop)
      :park
    when :prompt
      turn_block = ->(_task) { harness.session_manager.run_prompt(event.payload) }
      service_turn(turn_block)
      :park
    when :note
      harness.user_note_text = event.payload
      :park
    when :compact, :retry
      turn_block = ->(_task) { event.block.call }
      service_turn(turn_block)
      :park
    end
  end

  def service_pending_requests
    event_queue.admit_arrived
    while (event = event_queue.peek_processable(accepted_kinds: QueuedEvent::BLOCK_KINDS))
      event_queue.dispatch(event)
      begin
        event.block.call
      rescue StandardError, Interrupt => e
        push_event(type: :error_ctrl, content: ErrorText.label(e))
        record_task_error(e)
      end
    end
  end

  def service_turn(turn_block = @block)
    @job.mark_running
    @started_at = Time.now
    @turn_live = true
    @turn_done = false

    begin
      value = turn_block.call(self)
      service_pending_requests
    rescue StandardError, Interrupt => e
      push_event(type: :error_ctrl, content: ErrorText.label(e))
      record_task_error(e)
    ensure
      @turn_live = false
      @turn_done = true
      push_event(type: :done, result: value)
    end
    self
  end

  def elapsed_label
    return nil if @started_at.nil?

    secs = (Time.now - @started_at).to_i
    return "#{secs}s" if secs < 60

    "#{(secs / 60)}m #{format('%02d', secs % 60)}s"
  end

  def poll(timeout = DEFAULT_POLL_TIMEOUT)
    @registry.poll(timeout)
  rescue ThreadError
    nil
  end

  def outbox_empty?
    @registry.queue_empty?
  end

  def respond(value)
    @job.mark_awaiting(false)
    if @pending_reply
      @pending_reply << value
    else
      # No live request on this task: the value is a delivery for the job,
      # routed by Job#deliver (to the live worker if one runs).
      @job.deliver(value)
    end
  end

  # True while this job's worker thread runs. An idle worker (pending in the
  # pop) is alive: it is the loop's reader, and nothing revives it.
  def alive?
    !@thread.nil? && @thread.alive?
  end

  # Mid-run Ctrl+C: abort the TURN, not the worker. Answer what the turn owes,
  # post :stop, and raise only when this worker has a live round to unwind - an
  # idle worker takes the :stop from its own pop and keeps polling. The grace
  # waits for the unwound round's :done, which service_turn's ensure owes the
  # drain; the thread stays alive either way.
  def abort(timeout = DEFAULT_STOP_JOIN_TIMEOUT)
    unwinding = @turn_live
    signal_worker(:stop) { answer_owed_requests }
    return unless unwinding

    signal_thread(StopSignal)
    wait_for_turn_end(timeout)
  end

  # Force-stop for the run's shutdown: end the worker loop (post :shutdown),
  # unwind a live round (StopSignal) and wait with a short grace, killing the
  # thread if it is still alive. MainLoop#stop_all_workers calls this for every
  # job; a mid-run Ctrl+C aborts the TURN with #abort (:stop), not this.
  def stop(timeout = DEFAULT_STOP_JOIN_TIMEOUT)
    signal_worker(:shutdown) { answer_owed_requests }
    thread = @thread
    if thread&.alive?
      signal_thread(StopSignal)
      wait_for_turn_end(timeout)
      thread.kill if thread.alive?
    end
    @thread = nil
  end

  # Thread#raise re-raises into the CALLER too (measured), so the signal is
  # always posted from a helper thread that absorbs its own copy. The worker
  # claims the signal from its own slot (see #signal_worker) so a later
  # Thread#alive?/join never re-raises it.
  def signal_thread(error)
    thread = @thread
    return unless thread&.alive?

    @pending_signal = thread
    Thread.new do
      thread.raise(error) rescue error
    end
  end

  # Post +kind+ on the worker's own queue and answer what the turn owes. The
  # answer comes AFTER the post: answering first lets a blocked #request return
  # and immediately re-block on the next one, before the signal reaches the
  # thread (measured).
  def signal_worker(kind)
    event_queue.post(QueuedEvent.build(kind:, job_id: @job.id))
    yield
  end

  # Answered AFTER the signal is posted: answering first lets a blocked
  # #request return and immediately re-block on the next one, before the
  # signal reaches the thread (measured).
  def answer_owed_requests
    owed = @registry.jobs.select(&:awaiting?)
    had_live = !@pending_reply.nil?
    if had_live
      # A live request on THIS task blocks on the reply channel, not the queue.
      # Answer it so #request returns normally and the thread runs its
      # ensure/exit. The owning job was already counted in `owed`; drop it so
      # it is not ALSO answered into its queue.
      @pending_reply << Job::INTERRUPTED_ANSWER
      @pending_reply = nil
      @job.mark_awaiting(false)
      owed = owed.reject { |job| job.equal?(@job) }
    end
    owed.each { |job| job.respond(Job::INTERRUPTED_ANSWER) }
  end

  # The grace window for an unwound round: wait for the turn to END (its
  # @turn_done), not for the thread to die - a worker that survives an abort
  # keeps running. Thread#raise lands asynchronously, so a short settle first.
  def wait_for_turn_end(timeout)
    deadline = Time.now + timeout
    while @turn_live && Time.now < deadline
      sleep(0.01)
    end
    # The worker owns its signal: once its round has ended the worker's own
    # thread has taken (or will take) the raise, so the main thread drops its
    # claim. A signal still pending on a thread that is already dead is a
    # signal nobody can absorb - clear it rather than let a later join re-raise.
    @pending_signal = nil
  end

  # -- Task-thread side (called from inside the block) -----------------------

  def record_task_error(error)
    logger = @harness&.logger
    return unless logger

    logger.error ErrorText.detailed(error, "task thread raised")
  end

  def push_event(type:, origin: nil, content: nil, **extra)
    event = { type: type.to_sym, origin:, content: }
    event.merge!(extra) unless extra.empty?
    event[:job] = @job.id
    @registry << event
    event
  end

  def request(type, **payload)
    @pending_reply = Thread::Queue.new
    @job.mark_awaiting(true)
    push_event(type: :__request__, kind: type, **payload)
    reply = @pending_reply.pop
    @pending_reply = nil
    if reply.equal?(Job::INTERRUPTED_ANSWER)
      raise "task was stopped while waiting for response to '#{type}'"
    end
    reply
  end

  # -- Task-thread output helpers --------------------------------------------

  def self.current
    Thread.current[:harness_task]
  end

  def self.emit(type, origin:, content: nil)
    task = current
    return nil unless task

    task.push_event(type:, origin:, content:)
  end

  def self.puts(*args)
    task = current
    return unless task

    args = [""] if args.empty?
    args.each { |part| task.push_event(type: :text, origin: :task, content: part.to_s) }
    nil
  end

  # -- The ONE spinner (held on the task, driven by the MainLoop) --------------

  attr_reader :spinner
  def spinner=(sp); @spinner = sp; end

  def visible_spinner
    @spinner if @spinner&.running?
  end

  def clear_all_spinners
    return unless @spinner
    if @ui && @spinner.running?
      @spinner.clear_line
    end
    @spinner.stop
    @spinner = nil
  end

  # -- Drain loop entry (main thread) ----------------------------------------

  def prepare(harness: nil, ui:)
    @harness = harness if harness
    @ui      = ui
    settings = harness&.settings
    @renderer = UI::Renderer.new(
      palette: settings&.output_palette,
      markdown: settings&.markdown?,
      markdown_max_width: settings&.markdown_max_width)
    @note_editor = UI::Editor.new(ui.stdin) if ui.stdin && harness
    self
  end
end
