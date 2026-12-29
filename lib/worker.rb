# frozen_string_literal: true

require_relative "job"
require_relative "error_text"
require_relative "turn_engine_error"
require_relative "event_queue"
require_relative "queued_event"
require_relative "tool"

# Worker: one job's ASYNC runner - a thread that runs for the job's whole life,
# takes rounds off its own queue, and turns everything it produces into typed
# events on the ONE queue. It never touches a stream: the drain loop (MainLoop)
# is the run's only writer of console output (single-thread I/O rule).
# Design: doc/worker_design.md
class Worker
  # Raised INTO the worker thread to unwind a live round (the :stop rule);
  # #run_round rescues it like an Interrupt.
  StopSignal = Class.new(Interrupt)

  DEFAULT_POLL_TIMEOUT = 0.1

  # Grace #stop gives the worker thread before killing it.
  DEFAULT_STOP_JOIN_TIMEOUT = 0.5

  # The kinds `service_block_events` takes out of the staged window while a round
  # is live: the sender-owned Proc rounds, plus the job's own :save ask. A
  # :stop/:shutdown is NOT one of them: the sweep has nothing to call on a control
  # signal and only #dispatch may consume one (it carries the :stop discard rule).
  # The :save ask is a shape-:none kind that this list claims by name.
  SERVICE_KINDS = (
    QueuedEvent::SHAPES.select { |_kind, shape| shape == :block }.keys + [:save]
  ).freeze
  BLOCK_KINDS = SERVICE_KINDS - [:save]

  # Raised by the drain loop when the note editor saw EOF (Ctrl-D inside it
  # while editing a mid-turn note): aborts the turn like Ctrl+C.
  class NoteAbort < StandardError; end

  # Event types the drain loop treats as control flow (never stored or rendered).
  # :close is a lifecycle request handled in JobRegistry#record, not output.
  # :tool_call is the tool boundary an ACP client reads, not console output.
  CONTROL_EVENTS = %i[error_ctrl __request__ close tool_call].freeze

  # A round the user did not name (a :submit turn) keeps the loop's own default
  # wording rather than announcing itself.
  DEFAULT_ROUND_MESSAGE = "Working"

  # The spinner message each round kind states for its own wait.
  ROUND_MESSAGES = {
    prompt: DEFAULT_ROUND_MESSAGE,
    compact: "Compacting session",
    retry: "Re-sending the message chain",
    task: "Running a job",
    relay: "Relaying a peer message"
  }.freeze

  attr_reader :thread, :job, :registry
  attr_reader :logger
  # The job's event queue (QueuedEvent items); see #start.
  attr_reader :event_queue

  attr_accessor :turn_engine

  # A worker built for a job pushes onto the registry's ONE inbox and reads its
  # poll there; its own EventQueue is the worker's own inbox (see #start).
  def initialize(
    registry:,
    job:,
    logger:
  )
    # A worker has NO turn block of its own: every round arrives as a QueuedEvent
    # and #dispatch builds that round's block (see #start).

    # #request answers come back on the SEPARATE @pending_reply, so a steering
    # note (which the registry routes into the job's inbox) can never be mistaken
    # for a dialog answer.

    # live request's reply channel (one at a time)
    # @reply_lock guards the create/pop/nil and #respond's check+push: three
    # thread kinds touch the channel (worker, main, ACP).
    @reply_lock = Mutex.new
    @pending_reply = nil
    @registry = registry
    @job = job
    @logger = logger

    @thread  = nil

    # turn clock, set by #start
    @started_at = nil

    # true only while THIS worker's round is running
    @turn_live = false

    # this worker's round pushed its :done
    @turn_done = false

    @turn_engine = nil

    # the worker's own Thread#raise slot (see #signal_worker); nil once the
    # worker has taken the signal
    @pending_signal = nil

    # the kind of the round this worker is running (see #run_round); nil when idle
    @round_kind = nil

    # The ONE queue of this job's incoming events, shared with the job: the
    # worker loop admits QueuedEvents from it (see #start).
    @event_queue = job.event_queue
  end

  # -- Lifecycle ---------------------------------------------------------------

  # Spawn this job's worker thread and keep it running for the job's whole life
  # (owner design, issue #286 step 4). An idle worker is simply a thread pending
  # in the pop, polling its EventQueue - there is no park state, no revive and
  # no kill-and-respawn. The worker reference is published on Thread.current so
  # nested code finds it via `Worker.current`. No buffer reference is exposed to
  # worker code - the buffer is runner-side only.
  #
  # The loop admits QueuedEvents and dispatches them by kind: :submit runs a
  # turn when the worker is idle and is HELD as steering when a round is live,
  # :deliver is a value held for the turn's claim point (Job#take_held_notes);
  # a value that is still held when the worker idles gets a round of its own
  # (SessionManager#run_peer_messages), which is the idle half of that claim,
  # :task runs a round the run loop posted, :compact/:retry run as
  # mini-turns inside a live turn, :stop unwinds a live turn and the loop
  # CONTINUES, :shutdown ends the loop. A turn ends with a :done event; the
  # thread ends only on :shutdown.
  def start
    raise TurnEngineError,
      "worker for job #{@job.id} already has a worker" if @thread&.alive?

    @job.worker = self
    @thread = Thread.new do
      Thread.current[:harness_worker] = self
      Thread.current.name = "job-#{@job.id}"
      # A worker killed or StopSignal-raised out of its loop is the designed
      # end of a force-stop, not a bug to print.
      Thread.current.report_on_exception = false
      loop do
        # The pop IS the idle state: an empty inbox blocks here, so a round
        # posted while the worker idled is admitted by THIS step and dispatched.
        # The pop is bounded (measured, Ruby 4.0.7): an unbounded timed pop on a
        # cross-thread queue slept past pushes and never woke - the idle cadence
        # is DEFAULT_POLL_TIMEOUT, the same as the registry poll.
        # A nil pop is not "nothing to do": what is already staged is still
        # this worker's work, and #dispatch runs a staged submit as a turn.
        event = event_queue.admit_next(timeout: DEFAULT_POLL_TIMEOUT)
        # A staged window is claimed SIGNAL FIRST, and by a PEEK: the signal must
        # stay in the window for #dispatch to discard the work staged before it.
        # A control signal is exactly what a live round's safe point leaves staged
        # here (the sweep cannot run one), and the pop only ever sees the inbox,
        # so a claim of the window is the only way to reach it.
        event ||= event_queue.peek_staged_signal
        # Then the work of the window itself, in arrival order: a submit the user
        # typed while this worker idled is a turn of its own.
        event ||= event_queue.take_next_staged(:submit)
        # A peer's held answer is NOT a round, so the pop above can never run
        # it: without this claim a delivery that arrives while the job idles
        # stays staged until the NEXT prompt throws it away as a leftover note.
        # The idle half of the claim point: the delivery gets a relay round, and
        # the round claims the texts on THIS thread. A held submit stays a turn
        # of its own, so it is never swept into a peer's turn.
        event ||= relay_round_event if turn_engine && @job.pending_peer_deliveries.positive?
        break if dispatch(event) == :shutdown
      rescue StopSignal
        # A StopSignal that lands OUTSIDE a round is the abort's raise arriving
        # after its own round had ended - answering what a turn owes ends a turn
        # blocked in a request, so the raise is often a step behind the exit.
        # Absorb it: the :stop it posted is this loop's work, and the thread ends
        # on :shutdown alone (a dead worker leaves the job's queue with no reader).
        next
      end
      @thread = nil
    rescue StopSignal, Interrupt
      # The designed end of an abort/force-stop: unwind quietly.
      @thread = nil
    # rubocop:disable Lint/RescueException
    rescue Exception => e
      # Nothing else may leave this thread silently: report_on_exception is off
      # on purpose, so an unwinding failure would otherwise vanish and the job
      # would look alive with no reader.
      @thread = nil
      report_loop_error(e)
      # rubocop:enable Lint/RescueException
    end
    self
  end

  def submit_prompt(text)
    event_queue.post(QueuedEvent.build(kind: :submit, job_id: @job.id, payload: text))
    self
  end

  def submit_block(kind:, block:)
    event_queue.post(QueuedEvent.build(kind:, job_id: @job.id, block:))
    self
  end

  def dispatch(event)
    return :park if event.nil?

    # A round is refused only while THIS worker's own round is live; the live
    # turn's request boundary is where a second round lands. The job can read
    # :running with a round of this worker's behind it (#823): the claim ends
    # with the round, so a read here has the round live or staged for it.
    if @job.running? && @turn_live
      # A parked round stays at the head of the staged window: taking it out
      # here would let the next admit queue the new round BEHIND it.
      return :park
    end

    case event.kind
    when :submit
      # ONE kind for the user's text, and THIS is the only decision point: the
      # state park above already held it while a round of mine was live, so
      # reaching here means idle - the text names a turn.
      # A submit queued while this worker idled is a TURN the user typed, not a
      # steering note for some later turn: the worker takes the staged submits
      # in arrival order and runs each one.
      while event
        event_queue.dispatch(event)
        run_round(:submit) { turn_engine.session_manager.run_prompt(event.payload) }
        event = next_staged_submit
      end
      :park
    when :shutdown
      event_queue.dispatch(event)
      :shutdown
    when :stop
      # An abort's :stop reaches a worker that is not in a live round: nothing
      # to unwind, and the work staged before it is dead (the :stop rule). The
      # discard takes the signal itself out of the window too, so a signal found
      # mid-window by the loop's peek still carries the whole rule. The loop
      # keeps running.
      event_queue.discard_up_to(:stop)
      :park
    when :compact, :retry
      event_queue.dispatch(event)
      run_round(event.kind, &event.block)
      :park
    when :task
      # A round the run loop posted for a job it started: the block is the
      # whole task and its return value is this round's :done result, so the
      # registry finishes the job with it and delivers to the requester.
      event_queue.dispatch(event)
      run_round(:task, &event.block)
      :park
    when :relay
      # The idle half of the claim point (see #start): a peer's answer arrived
      # while this job had no live turn, so it gets a turn of its own whose
      # only work is to put the messages in the chain and answer them. The
      # claim runs HERE, on the thread that owns the staged window, so a
      # claimed text cannot be stranded between claim and injection.
      event_queue.dispatch(event)
      run_round(:relay) { turn_engine.session_manager.run_peer_messages }
      :park
    when :save
      # A save is not a round: it writes this job's own session on THIS thread
      # and owes no :done. A :save staged behind a live round is taken by
      # #service_block_events at the round's next safe point.
      event_queue.dispatch(event)
      perform_save
      :park
    else
      # A delivered value is not a round and its VALUE is never executed: it
      # stays HELD in the staged window (never re-posted - a re-post is a
      # busy-loop) until a turn claims it. A live turn claims it at its request
      # boundary (Job#take_held_notes); an IDLE worker rounds it with a :relay
      # instead (see #start), which is the same claim point seen from the idle
      # side. A job with no turn at all is read with Job#take_value.
      :park
    end
  end

  # The round the idle worker posts for itself to relay a held peer answer.
  def relay_round_event
    QueuedEvent.build(
      kind: :relay,
      job_id: @job.id,
      block: -> { turn_engine.session_manager.run_peer_messages })
  end

  # The next staged submit this worker runs, or nil when the round must go back
  # to the loop. A staged control signal OUTRANKS arrival order here: a :stop
  # staged behind a queued submit makes that submit dead work, so the signal goes
  # to the loop's #dispatch (which applies that rule by discarding up to itself)
  # rather than being stepped over.
  def next_staged_submit
    return nil if event_queue.peek_staged_signal

    event_queue.take_next_staged(:submit)
  end

  # Admit what arrived and take the work this worker owes while a round is live:
  # the sender-owned block events (:compact/:retry) and any :save ask, each
  # picked from WHEREVER it sits in the staged window (a save is wanted sooner
  # than later, so it does not wait behind the events queued before it). A
  # submit is NOT claimed here - the live turn claims it at its own request
  # boundary (TurnRunner), and a delivered value waits for that same claim point.
  def service_block_events
    event_queue.admit_arrived
    # One ask writes the WHOLE current chain, so the asks this sweep takes out
    # are one write, not N: a long round accumulates one ask per heartbeat beat
    # and every one after the first would rewrite byte-identical state (#673).
    # Each ask is still removed from the window; the single write comes AFTER the
    # sweep's block events, so a :compact served beside them is captured.
    save = false
    loop do
      # control: false - the sweep runs what it claims, and a control signal has
      # no block to run: it stays staged for #dispatch, whose :stop rule also
      # discards the work queued before it. The signal does not stop the sweep:
      # events staged AFTER it survive that rule, so they are still served.
      event = event_queue.peek_processable(accepted_kinds: SERVICE_KINDS, control: false)
      break if event.nil?

      event_queue.dispatch(event)
      if event.kind == :save
        save = true
        next
      end

      begin
        event.block.call
      rescue StandardError, Interrupt => e
        push_event(type: :error_ctrl, content: ErrorText.label(e))
        record_worker_error(e)
      end
    end
    perform_save if save
  end

  # Write THIS job's own session, on the worker thread that owns its chain.
  # A save whose files are already on disk writes nothing and says so at debug
  # (issue #766): the heartbeat asks every interval, and the info line belongs
  # to a save that actually wrote. A failed save is reported, never fatal: the
  # run keeps working and the exit save still writes the job.
  # +tag+ names the moment in the info line, so a save the run asked for and one
  # a worker takes before it blocks are told apart.
  def perform_save(tag: "on request")
    saved = turn_engine&.session_manager&.save_job_session

    if saved
      logger.info("job #{@job.id} saved #{tag}")
    else
      logger.debug("job #{@job.id} save skipped: nothing changed on disk")
    end
  rescue StandardError => e
    push_event(type: :error_ctrl, content: ErrorText.label(e))
    record_worker_error(e, "job #{@job.id} save failed")
  end

  # One round. The block is a PARAMETER, never state: #dispatch builds it from
  # the event it is running, so a worker can never re-run a previous round's block.
  def run_round(kind, &block)
    # The round announces its own wait: a round whose work emits no
    # :spinner_detail of its own (an idle /retry) would otherwise run with no
    # feedback at all - the loop's bare default only ever shows on an idle tick.
    @round_kind = kind
    announce_round
    @job.mark_running
    @started_at = Time.now
    @turn_live = true
    @turn_done = false

    begin
      value = block.arity.zero? ? block.call : block.call(self)
      service_block_events
    rescue StandardError, Interrupt => e
      push_event(type: :error_ctrl, content: ErrorText.label(e))
      record_worker_error(e)
    ensure
      @turn_live = false
      @turn_done = true
      @round_kind = nil
      # The claim ends with the round: released before :done, so no reader
      # sees a round's end with its claim still standing (#823).
      @job.release_running
      # The kind travels: the registry finishes a job only on a round that owes
      # a result (a :task), not on a relay or a prompt round.
      push_event(type: :done, result: value, round: kind)
    end
    self
  end

  def elapsed_label
    return nil if @started_at.nil?

    secs = (Time.now - @started_at).to_i
    return "#{secs}s" if secs < 60

    "#{(secs / 60)}m #{format('%02d', secs % 60)}s"
  end

  def announce_round
    return if @round_kind.nil?

    push_event(
      type: :spinner_detail,
      origin: :worker,
      content: { message: ROUND_MESSAGES.fetch(@round_kind, DEFAULT_ROUND_MESSAGE) })
  end

  def poll(timeout = DEFAULT_POLL_TIMEOUT)
    @registry.poll(timeout)
  rescue ThreadError
    nil
  end

  def respond(value)
    @job.mark_awaiting(false)
    answered = @reply_lock.synchronize do
      if @pending_reply
        # The answer goes to the blocked reply channel; the held notes are taken
        # by #request on the worker thread (the answerer cannot touch a worker
        # blocked in the reply pop). Check AND push under one lock: a nil in
        # between drops the answer into an abandoned channel.
        @pending_reply << value
        true
      end
    end
    return if answered

    # No live request on this worker: the value is a delivery for the job,
    # routed by Job#deliver (to the live worker if one runs).
    @job.deliver(value)
  end

  # True while this job's worker thread runs. An idle worker (pending in the
  # pop) is alive: it is the loop's reader, and nothing revives it.
  def alive?
    !@thread.nil? && @thread.alive?
  end

  # True while THIS worker has a round running: the window where a note can
  # still reach the model (Job#turn_live? reads it to route a note to the inbox).
  def turn_live?
    @turn_live
  end

  # Mid-run Ctrl+C: abort the TURN, not the worker. Answer what the turn owes,
  # post :stop, and raise only when this worker has a live round to unwind - an
  # idle worker takes the :stop from its own pop and keeps polling. The grace
  # waits for the unwound round's :done, which #run_round's ensure owes the
  # drain; the thread stays alive either way.
  def abort(timeout = DEFAULT_STOP_JOIN_TIMEOUT)
    unwinding = @turn_live
    signal_worker(:stop) { answer_owed_requests }
    return unless unwinding

    signal_thread(StopSignal)
    wait_for_turn_end(Time.now + timeout)
  end

  # Force-stop for the run's shutdown: end the worker loop (post :shutdown),
  # unwind a live round (StopSignal), then give the LOOP the rest of ONE grace
  # to read the event - the thread is killed only if it did not, and the staged
  # window goes with it. MainLoop#stop_all_workers calls this for every job; a
  # mid-run Ctrl+C aborts the TURN with #abort (:stop), not this.
  def stop(timeout = DEFAULT_STOP_JOIN_TIMEOUT)
    signal_worker(:shutdown) { answer_owed_requests }
    thread = @thread
    if thread&.alive?
      # ONE budget for both waits - the round's unwind and the loop's read of the
      # :shutdown; killing in the gap left the event unread. The raise goes in
      # only for a live round (#abort's rule): one that lands as an idle loop is
      # leaving ends the thread on the SIGNAL, and the join re-raises it here.
      unwinding = @turn_live
      deadline = Time.now + timeout
      signal_thread(StopSignal) if unwinding
      wait_for_turn_end(deadline)
      thread.join(grace_left(deadline)) if thread.alive?
      thread.kill if thread.alive?
      # A kill is asynchronous: give the thread the moment to actually die
      # before the gone-checks below read it.
      thread.join(0.2) if thread.alive?
      # The claim goes with the thread: a gone worker can never stage again, so
      # the window is handed back (EventQueue#release_worker_claim).
      event_queue.release_worker_claim unless thread.alive?
    end
    # A gone thread never reads the control signals its inbox still holds: the
    # :shutdown stop posted to end it, or an abort's :stop that raced the kill.
    # A rebuilt worker would admit the stale :shutdown and end before any round
    # runs - the job with no reader again - so the dead worker's signals go with
    # it (a worker that never ran has nothing to purge).
    event_queue.purge_inbox(%i[stop shutdown]) if thread && !thread.alive?

    # A thread that is gone can never unwind a claim: a killed round never ran
    # its ensure, and a claim posted to a reader that never admitted the round
    # dies with the worker. A round that ended released its own (#823).
    @job.release_running unless thread&.alive?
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
    answered = @reply_lock.synchronize do
      if @pending_reply
        # A live request on THIS worker blocks on the reply channel, not the
        # queue. Answer it so #request returns normally and the thread runs its
        # ensure/exit. Push AND nil under ONE lock: a nil between the two
        # crashes #request's pop instead of stopping the round cleanly.
        @pending_reply << Job::INTERRUPTED_ANSWER
        @pending_reply = nil
        true
      end
    end
    if answered
      # The owning job was already counted in `owed`; drop it so it is not ALSO
      # answered into its queue.
      @job.mark_awaiting(false)
      owed = owed.reject { |job| job.equal?(@job) }
    end
    owed.each { |job| job.respond(Job::INTERRUPTED_ANSWER) }
  end

  # The grace window for an unwound round: wait for the turn to END (its
  # @turn_done), not for the thread to die - a worker that survives an abort
  # keeps running. +deadline+ is absolute because #stop spends ONE grace on this
  # wait and on the join that follows it.
  def wait_for_turn_end(deadline)
    while @turn_live && Time.now < deadline
      sleep(0.01)
    end
    # The worker owns its signal: once its round has ended the worker's own
    # thread has taken (or will take) the raise, so the main thread drops its
    # claim. A signal still pending on a thread that is already dead is a
    # signal nobody can absorb - clear it rather than let a later join re-raise.
    @pending_signal = nil
  end

  # What is left of a grace that started earlier, never negative.
  def grace_left(deadline)
    [deadline - Time.now, 0.0].max
  end

  # -- Worker-thread side (called from inside the block) -----------------------

  def record_worker_error(error, msg = "worker thread raised")
    logger.error(ErrorText.detailed(error, msg))
  end

  # The worker loop's own last resort (see #start).
  def report_loop_error(error)
    record_worker_error(error, "worker thread for job #{@job.id} died")
  end

  def push_event(type:, origin: nil, content: nil, **extra)
    event = { type: type.to_sym, origin:, content: }
    event.merge!(extra) unless extra.empty?
    event[:job] = @job.id
    @registry << event
    event
  end

  def request(type, **payload)
    # The chain reaches disk BEFORE the wait: while the reply is outstanding this
    # thread acts on nothing, so a :save ask posted meanwhile waits in the staged
    # window until the pop returns (#792). Nothing appends while it waits - the
    # turn loop is suspended in here - so this one write is the round's record.
    perform_save(tag: "before blocking")
    # Create the channel AND mark the wait under ONE lock: a teardown that
    # answers owed requests in between must not leave the flag set on a request
    # it already answered. The channel is captured by a local: the synchronize
    # block's value would be the mark_awaiting return, not the queue.
    queue = Thread::Queue.new
    @reply_lock.synchronize do
      @pending_reply = queue
      # The KIND rides along: the status line's action-needed marker is about
      # DIALOGS, and this is the one place that knows what was asked (issue #753).
      @job.mark_awaiting(true, kind: type)
    end
    push_event(type: :__request__, kind: type, **payload)
    # The reply pop blocks the worker, so everything posted while the request
    # was outstanding waits in the queue. Unblocking here is what lets the
    # turn's NEXT request claim them.
    begin
      reply = queue.pop
      # Nil OUR channel right after the pop: between the pop and the nil-out a
      # responder answers into a channel this worker never reads again, and a
      # late StopSignal must not strand it. Nil only OUR channel: a teardown
      # may already have nil-ed it.
      @reply_lock.synchronize { @pending_reply = nil if @pending_reply.equal?(queue) }
    ensure
      service_block_events
    end
    if reply.equal?(Job::INTERRUPTED_ANSWER)
      raise "the turn was stopped while waiting for response to '#{type}'"
    end
    reply
  end

  # -- Worker-thread output helpers --------------------------------------------

  def self.current
    Thread.current[:harness_worker]
  end

  def self.emit(type, origin:, content: nil)
    worker = current
    return nil unless worker

    worker.push_event(type:, origin:, content:)
  end

  def self.puts(*args)
    worker = current
    return unless worker

    args = [""] if args.empty?
    args.each { |part| worker.push_event(type: :text, origin: :task, content: part.to_s) }
    nil
  end

  # The worker's own context: its engine. The renderer, the spinner, the
  # console and the note editor all belong to the drain loop (MainLoop), the
  # run's only writer of output and the owner of stdin.
  def prepare(turn_engine: nil)
    @turn_engine = turn_engine if turn_engine
    self
  end
end
