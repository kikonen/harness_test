# frozen_string_literal: true

require_relative "queued_event"

# EventQueue: one job's event queue (issue #286 step 2; design:
# doc/unified_loop_design.md). Two zones:
#
# - INBOX: a Thread::Queue - the cross-thread arrival channel (post is legal
#   from any thread; pop blocks with a timeout).
# - STAGED: a plain Array - the worker-owned working window. Ruby's
#   Thread::Queue has no peek (measured), so peeking, per-kind processing
#   windows and discard-up-to-:stop all live on the staged array, never on
#   the inbox.
#
# No kind is special to the queue (owner rule, issue #286): the queue keeps
# arrival order and nothing else. A submit is ONE verb; whether it runs a turn
# or is held for the turn's next safe point is the worker's decision read from
# its own state (idle or running), never a queue rule.
#
# Ownership (owner rule): the MAIN thread may only post. Everything that
# INSPECTS or reorders what has arrived - admit, peek, dispatch, discard -
# belongs to the worker thread, and the queue enforces it: the staged window
# records its thread and a staged step from a foreign thread raises. The main
# thread reads only post, the emptiness probes and the snapshot accessors.
# A force-stop is the one way a foreign thread takes the window over: the claim
# goes with the worker's thread once that thread is gone (#release_worker_claim).
class EventQueue
  def initialize
    @inbox  = Thread::Queue.new
    @staged = []
    # The thread that first admitted an event (the worker); nil until then.
    @admitter = nil
  end

  # Thread-safe arrival. Returns the event so a poster can keep the reference.
  def post(event)
    @inbox << event
    event
  end

  # Hand the window back. The rule catches TWO LIVE threads staging into one
  # window, and a gone thread can never stage again: a force-stop releases its
  # claim (Worker#stop) and the next thread to admit names the window - so
  # Job#take_value can read a finished peer's answer, and a rebuilt worker starts.
  def release_worker_claim
    @admitter = nil
  end

  # Take the inbox's events of +kinds+ out WITHOUT staging them: a force-stop
  # kills the thread that would have read the signals stop posted to end it,
  # and a rebuilt worker must not inherit the dead worker's control signals -
  # its first admit would end the loop before any round runs. The inbox is the
  # cross-thread arrival channel and the worker thread is gone, so draining it
  # needs no window claim; every other arrival is re-posted in order. Returns
  # the number of events purged.
  def purge_inbox(kinds)
    kept = []
    purged = 0
    loop do
      begin
        event = @inbox.pop(true)
      rescue ThreadError
        break
      end

      if kinds.include?(kind_of(event))
        purged += 1
      else
        kept << event
      end
    end
    kept.each { |event| @inbox << event }
    purged
  end

  # Block until one event arrives (or the timeout passes) and move it into the
  # staged array. Returns the admitted event, or nil on timeout.
  def admit_next(timeout: nil)
    begin
      event = @inbox.pop(true)
    rescue ThreadError
      event = @inbox.pop(false, timeout:)
      return nil if event.nil?
    end
    stage(event)
  end

  # Drain everything already arrived (non-blocking) and admit it. Returns the
  # count admitted - the worker calls this before deciding what to run.
  def admit_arrived
    # Pop dry ONCE into a buffer, then stage: staging inside the pop loop lets
    # a same-thread poster re-fill the inbox and livelock the drain.
    drained = []
    loop do
      drained << @inbox.pop(true)
    rescue ThreadError
      break
    end
    drained.each { |event| stage(event) }
    drained.size
  end

  # The next staged event that is processable in the window of kinds the worker
  # currently accepts. nil when nothing staged qualifies - the rest stays
  # staged, in arrival order.
  #
  # +control+ is the CLAIMER's policy on a shape-:none kind, not a rule of the
  # window: the worker loop must always see a :stop/:shutdown (a control signal
  # can never be held), while a claim point that has no way to RUN one - a live
  # round's safe point - passes false so the signal stays staged for #dispatch,
  # which owns the discard rule it carries. A control event carries no block
  # (QueuedEvent.build), so a claimer that assumes one ends up calling nil.call.
  def peek_processable(accepted_kinds: [], control: true)
    claim_worker_step
    @staged.find do |event|
      accepted_kinds.include?(kind_of(event)) ||
        (control && control_kind?(event))
    end
  end

  # The first staged control signal (shape :none: :save/:stop/:shutdown), or nil
  # when none is staged. A signal is the ONE staged event that outranks arrival
  # order: it is never held for a claim point, because #discard_up_to(:stop)
  # makes the work staged BEFORE it dead. So a worker claims a signal first and
  # whatever the window holds behind it second.
  def peek_staged_signal
    claim_worker_step
    @staged.find { |event| control_kind?(event) }
  end

  # Remove one staged event from the array (the dispatch step takes it out of
  # the window). Returns the event, or nil when it was not staged.
  def dispatch(event)
    claim_worker_step
    @staged.delete(event)
  end

  # Discard staged work up to and INCLUDING the first event of +kind+ (the
  # :stop rule: work queued before a stop is dead, events after it survive).
  # The signal itself goes with them, which is why a worker that found a :stop
  # mid-window (a peek, not a take) applies the whole rule in this one call.
  # Returns the discarded events.
  def discard_up_to(kind)
    claim_worker_step
    index = @staged.index { |event| kind_of(event) == kind }
    return [] if index.nil?

    @staged.slice!(0..index)
  end

  # Take out every staged event of +kind+ (arrival order) and hand the events
  # back; everything else stays staged. A worker round's safe point claims the
  # held submits this way, and a held submit never displaces the value queued
  # beside it.
  def take_staged(kind)
    claim_worker_step
    taken = @staged.select { |event| kind_of(event) == kind }
    taken.each { |event| @staged.delete(event) }
    taken
  end

  # Take the FIRST staged event of +kind+ (arrival order), or nil when none is
  # staged. The idle worker runs queued submits this way: one admit, one turn,
  # in the order the user typed them.
  def take_next_staged(kind)
    claim_worker_step
    event = @staged.find { |candidate| kind_of(candidate) == kind }
    @staged.delete(event) if event
    event
  end

  # Remove these EXACT staged events (identity), leaving everything else staged
  # in arrival order. A claim that must keep two kinds interleaved in the order
  # they arrived - a turn's held submits AND a peer's held answers - selects
  # them itself and drops them here, rather than taking each kind separately and
  # losing the interleaving.
  def drop_staged(events)
    claim_worker_step
    Array(events).each { |event| @staged.delete(event) }
    events
  end

  # The staged events themselves (identity order, arrival order), readable from
  # any thread as a diagnostic snapshot. A claim point selects from this and
  # hands the selection back to #drop_staged, which is the only thread-safe way
  # to take them out.
  def snapshot
    @staged.dup
  end

  # Kinds currently staged (duplicates kept, arrival order): a diagnostic
  # snapshot, readable from any thread. It answers what is staged; it is not
  # a posting rule, because the main thread never acts on the staged window.
  def pending_kinds
    @staged.map { |event| kind_of(event) }
  end

  def staged_size
    @staged.size
  end

  def inbox_empty?
    @inbox.empty?
  end

  def staged_empty?
    @staged.empty?
  end

  private

  # A control signal carries neither payload nor block: the queue must be able
  # to name it without a kind list, so it reads the ONE shape table.
  def control_kind?(event)
    return false unless event.respond_to?(:kind)

    QueuedEvent::SHAPES[event.kind] == :none
  end

  # A raw value (a bare deliver) may sit in the queue too: Job#take_value admits one
  # when a reader pulls a delivery. Only a QueuedEvent has a kind; a raw value
  # reads as a :deliver.
  def kind_of(event)
    event.respond_to?(:kind) ? event.kind : :deliver
  end

  def stage(event)
    claim_worker_step
    @staged << event
    event
  end

  # The staged window belongs to ONE thread: the first admit names it (the
  # worker), and a staged step from any other thread is the threading bug the
  # unified queue exists to prevent - raised rather than silently raced.
  def claim_worker_step
    owner = (@admitter ||= Thread.current)
    return if owner.equal?(Thread.current)

    raise "EventQueue staged window belongs to #{owner.name.inspect}, " \
      "not #{Thread.current.name.inspect}"
  end
end
