# frozen_string_literal: true

require_relative "queued_event"

# A graph node with its own buffer and inbox, and NO outbox: its events go to the
# registry's ONE queue tagged with its id. Design: doc/task_model_design.md.
class Job
  # A timed job's dependency is a clock predicate, not a job, so a plain
  # job-to-job DAG is not enough.
  KINDS = %i[main sub_agent command timed].freeze

  STATUSES = %i[pending running finished].freeze

  # Types the executor handles as control flow: they are never stored as
  # output, so the registry's single writer must skip them.
  CONTROL_TYPES = %i[error_ctrl __request__].freeze

  # A background job cannot be shown a dialog, so its request is answered with a
  # value the tool can return to the model. Grant dialogs are never denied -
  # denying one would stop the job from working at all.
  DENIED_ANSWER = "error: dialog denied (background job)"

  # What an interrupted turn delivers to a request it still owes: a stop
  # signal is not an answer, so a blocked requester needs a value a tool can
  # hand back.
  INTERRUPTED_ANSWER = "cancelled: the turn was interrupted"

  # Same timeout as the drain loop, so a poll costs the same everywhere.
  DEFAULT_POLL_TIMEOUT = 0.1

  attr_reader :id, :kind, :status, :result, :registry, :buffer, :inbox
  attr_reader :dependencies, :requested_by, :harness

  attr_accessor :worker

  # The half-typed mid-turn note the editor hands back for the NEXT read. It is
  # the UI's state about this job, so it lives on the job: the worker is the
  # async side and is re-built per job, while the loop that runs the editor reads
  # and writes it on the main thread.
  attr_accessor :note_draft

  def initialize(
    id:,
    kind:,
    registry:,
    buffer:,
    dependencies: [],
    requested_by: nil,
    harness: nil
  )
    raise ArgumentError, "unknown job kind: #{kind}" unless Job::KINDS.include?(kind)

    @id           = id
    @kind         = kind
    @registry     = registry
    @buffer       = buffer
    @inbox        = Thread::Queue.new
    @dependencies = dependencies
    @requested_by = requested_by
    @harness      = harness
    @status       = :pending
    @awaiting     = false
  end

  def attach_harness(harness)
    raise HarnessError, "job #{@id} already has a harness" if @harness

    # The harness reaches this job through its session manager: the turn on
    # this harness claims the steering notes held for THIS job (TurnRunner).
    # A stand-in harness (specs) has no session manager: no turn, no claim.
    manager = harness.respond_to?(:session_manager) ? harness.session_manager : nil
    manager&.owner_job = self
    @harness = harness
    harness
  end

  def pending?
    @status == :pending
  end

  def running?
    @status == :running
  end

  def finished?
    @status == :finished
  end

  # A worker round started on this job. A job a worker drives is NEVER
  # :finished: its turn's :done only ends the TURN, and the job stays open for
  # the next submit (an aborted turn included). Only an explicit #finish - a
  # job with no live worker, or one closed on purpose - ends the JOB and lets
  # the registry drop it.
  def mark_running
    @status = :running
    reopen
  end

  # Re-open a job whose worker round ENDED, so the same worker can take the
  # next turn. Only a finished job re-opens, and only while a live worker still
  # owns it: that is what keeps Job#finish's retain rule meaningful for a job
  # nobody is driving anymore.
  def reopen
    @status = :running if @status == :finished && @worker&.alive?
    @status
  end

  def request_save
    @harness&.request_save
  end

  def restore_status(status)
    symbol = status.to_sym
    return nil unless Job::STATUSES.include?(symbol)

    @status = symbol
  end

  def awaiting?
    @awaiting
  end

  # A request is outstanding AND this job's own worker is live: the worker is
  # blocked in its reply pop and dispatches NOTHING until the answer arrives.
  # A submit in that window belongs in the inbox (Job#deliver), where the round
  # can take it at its next safe point; posting it on the blocked worker's
  # EventQueue would bury it under the round's remaining queue.
  def request_pending?
    awaiting? && !@worker.nil? && @worker.alive?
  end

  # A live turn is running on this job's worker: a note typed now belongs in
  # the inbox so the round's live request boundary can claim it (see #deliver).
  def turn_live?
    @status == :running && !@worker.nil? && @worker.turn_live?
  end

  def mark_awaiting(value = true)
    @awaiting = value
  end

  # Take the steering notes held for this job (see #deliver): a live round's
  # request boundary consumes them. Notes are a channel of their own - a note
  # never displaces another value, so the inbox is drained and the non-note
  # deliveries are put back in order. A note the loop posted on the worker's
  # queue (a job marked running before its round was admitted) is taken from
  # the staged array too: it must not sit there until the round ends and be
  # dispatched as a note with no live turn.
  def take_held_notes
    notes = []
    held = []
    while (value = @inbox.pop(false, timeout: 0))
      note?(value) ? notes << value : held << value
    end
    if @worker&.turn_live?
      @worker.event_queue.staged_notes.each do |event|
        notes << registry.note_event(event.payload)
      end
    end
    held.each { |value| @inbox << value }
    notes
  end

  # Answer this job's outstanding request. A job whose worker is LIVE blocks in
  # that worker's own reply queue, so the answer belongs there - delivering it to
  # the inbox instead leaves the worker blocked forever and the turn never
  # resumes. With no live worker the value is a delivery for the job itself.
  def respond(value)
    mark_awaiting(false)
    worker = @worker
    return deliver(value) unless worker&.alive?

    # The answer goes to the blocked reply channel FIRST: until the worker is
    # unblocked it cannot dispatch anything, notes included.
    worker.respond(value)
  end

  def push_event(type:, origin: nil, content: nil, **extra)
    event = { type: type.to_sym, origin:, content:, job: id }
    event.merge!(extra) unless extra.empty?
    registry << event
    event
  end

  def ready?
    dependencies.all? do |dep|
      dep.respond_to?(:finished?) ? dep.finished? : dep.call
    end
  end

  def finish(result = nil)
    return nil if finished?

    @status = :finished
    @result = result
    requested_by&.deliver(result)
    registry.retain(self)
    result
  end

  def interrupt
    respond(Job::INTERRUPTED_ANSWER) if awaiting?
  end

  def deliver(value)
    # A note needs a LIVE TURN to fold it. During a turn (or while a request is
    # outstanding) the note waits in the inbox, where the round's live request
    # boundary claims it (Worker#take_held_notes). With no live turn there is no
    # boundary to wait for: the note goes on the worker's queue, where the :note
    # dispatch reports it as left over instead of writing a slot nobody injects.
    if note?(value) && !request_pending? && !turn_live? && @worker&.alive?
      @worker.event_queue.post(
        QueuedEvent.build(kind: :note, job_id: id, payload: value[:content]))
      return value
    end
    # No dispatcher available (a blocked round, or a job whose worker ended):
    # the note stays in the inbox so a later round's turn can take it, instead
    # of vanishing with no mailbox write and no discard report. Two notes in
    # flight: the latest line wins, as the mailbox rule.
    pending = @inbox.size == 1 ? @inbox.pop(true) : nil
    if pending && !(note?(value) && note?(pending))
      @inbox << pending
      @inbox << value
      return value
    end
    @inbox << value
    value
  end

  def inbox_empty?
    @inbox.empty?
  end

  def poll(timeout = DEFAULT_POLL_TIMEOUT)
    @inbox.pop(false, timeout:)
  rescue ThreadError
    nil
  end

  def to_s
    "job ##{id} #{kind} #{status}"
  end

  private

  def note?(value)
    value.is_a?(Hash) && value[:type] == :note
  end
end
