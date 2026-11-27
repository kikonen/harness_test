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

    # this worker's loop has ended (revive guard)
    @parked = false

    # a :stop reached this worker's own loop
    @stop_requested = false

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

  def start
    if @parked
      @thread&.kill
      @parked = false

      event_queue.discard_up_to(:stop)
      event_queue.discard_queued(:stop)
    end

    @started_at = Time.now if @block
    @job.worker = self

    @thread = nil
    @thread = Thread.new do
      Thread.current[:harness_task] = self
      Thread.current.name = "job-#{@job.id}"
      Thread.current.report_on_exception = false

      service_turn(@block) if (turn_block = @block)
      loop do
        begin
          event = event_queue.admit_next
        rescue StopSignal
          @stop_requested = true
          next
        end
        if event&.kind == :stop
          service_turn(@block) if @turn_live && @block
          break
        end
        break if dispatch(event) == :shutdown
      end

      event_queue.admit_next if @parked
      @thread = nil if @thread&.equal?(Thread.current)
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
    return :park if @parked
    return :park if event.nil?

    event_queue.dispatch(event)

    return :park if @job.running? && @turn_live

    case event.kind
    when :shutdown
      :shutdown
    when :stop
      # Parked here: the staged work before it was already discarded by the
      # loop; nothing to unwind.
      :park
    when :prompt
      @block = ->(_task) { harness.session_manager.run_prompt(event.payload) }
      service_turn(@block)
      :park
    when :note
      harness.user_note_text = event.payload
      :park
    when :compact, :retry
      @block = ->(_task) { event.block.call }
      service_turn(@block)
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
      value = @block.call(self)
      service_pending_requests
    rescue StandardError, Interrupt => e
      push_event(type: :error_ctrl, content: ErrorText.label(e))
      record_task_error(e)
    ensure
      @turn_live = false
      @turn_done = true
      push_event(type: :done, result: value)
    end

    if @stop_requested
      park_worker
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
      # routed by Job#deliver (to the parked worker if one lives).
      @job.deliver(value)
    end
  end

  def alive?
    !@thread.nil? && @thread.alive? && !@parked
  end

  def parked?
    @parked
  end

  def abort(timeout = DEFAULT_STOP_JOIN_TIMEOUT)
    signal_worker(:stop, timeout, shutdown_loop: @turn_live) { answer_owed_requests }
  end

  def stop(timeout = DEFAULT_STOP_JOIN_TIMEOUT)
    signal_worker(:shutdown, timeout, shutdown_loop: true) { answer_owed_requests }
    @thread = nil
  end

  def answer_owed_requests
    owed = @registry.jobs.select(&:awaiting?)
    had_live = !@pending_reply.nil?
    if had_live
      @pending_reply << Job::INTERRUPTED_ANSWER
      @pending_reply = nil
      @job.mark_awaiting(false)
      owed = owed.reject { |job| job.equal?(@job) }
    end
    owed.each { |job| job.respond(Job::INTERRUPTED_ANSWER) }
  end

  def park_worker
    @parked = true
    event_queue.discard_up_to(:stop)
  end

  def signal_worker(kind, timeout, shutdown_loop:)
    event_queue.post(QueuedEvent.build(kind:, job_id: @job.id))
    yield
    return unless shutdown_loop

    thread = @thread
    return unless thread&.alive?

    Thread.new do
      thread.raise(StopSignal) rescue StopSignal
    end
    deadline = Time.now + timeout

    until @parked || !thread.alive?
      break if Time.now >= deadline
      sleep(0.01)
    end

    thread.kill if kind == :shutdown && thread.alive?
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

  def start_parked
    @block = nil
    start
  end
end
