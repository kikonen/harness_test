# frozen_string_literal: true

require_relative "queued_event"
require_relative "event_queue"

# A graph node with its own buffer and inbox, and NO outbox: its events go to the
# registry's ONE queue tagged with its id. Design: doc/task_model_design.md.
class Job
  # A timed job's dependency is a clock predicate, not a job, so a plain
  # job-to-job DAG is not enough.
  KINDS = %i[main sub_agent command timed].freeze

  # HOW a job was launched (agent.explore -> :explore, agent.spawn -> :spawn, a
  # plain CLI/command/timed job -> nil). Each launch maps to a row of lifecycle
  # CAPABILITIES; the lifecycle code (JobRegistry#record and the agent tools)
  # reads the capability PREDICATES below, never a raw flag and never the kind -
  # so a new conversable sub-agent type or nesting is a NEW ROW here, not an edit
  # to the lifecycle. closes_on_done is the axis Step B adds: false means a
  # round's :done does NOT close the job (it stays open for another message, only
  # an explicit close ends it), so it never becomes a finished/trim candidate by
  # construction. A launch with no row (a legacy/CLI job) falls back to a job
  # whose :done closes it - the behavior every job had before Step B.
  LAUNCH_CAPS = {
    # explore: agent.explore - one-off researcher (run once, answer, close)
    # spawn:   agent.spawn - conversable peer (answer, stay open for another message)
    explore: { closes_on_done: true },
    spawn: { closes_on_done: false }
  }.freeze
  DEFAULT_CAPS = { closes_on_done: true }.freeze
  LAUNCHES = LAUNCH_CAPS.keys.freeze

  # :interrupted is a SAVED status only: SystemRecord writes it for a :running
  # job whose claim no round backs when the save ran (#823: a round releases
  # its own claim at its end, so an ended round saves as :pending). A live job
  # never holds it (its status stays :running until a round ends or a #finish
  # closes it).
  STATUSES = %i[pending running interrupted finished].freeze

  # The header a peer's message carries in the receiving conversation. The
  # sending job is named in it so a turn can tell WHICH peer answered.
  PEER_MESSAGE_PREFIX = "Message from another agent"

  # Types the executor handles as control flow: they are never stored as
  # output, so the registry's single writer must skip them. :close is the
  # parent's explicit-close request for a conversable peer (agent.close).
  # :tool_call is the tool boundary an ACP client reads off the inbox.
  CONTROL_TYPES = %i[error_ctrl __request__ close tool_call].freeze

  # What an interrupted turn delivers to a request it still owes: a stop
  # signal is not an answer, so a blocked requester needs a value a tool can
  # hand back.
  INTERRUPTED_ANSWER = "cancelled: the turn was interrupted"

  # Same timeout as the drain loop, so a poll costs the same everywhere.
  DEFAULT_POLL_TIMEOUT = 0.1

  attr_reader :id, :kind, :status, :result, :registry, :buffer
  attr_reader :dependencies, :requested_by, :harness
  # The ONE queue of this job's incoming events (QueuedEvent items).
  attr_reader :event_queue

  # The id this job's requester is named by (nil when nobody asked for it).
  attr_reader :requester_id

  # HOW this job was launched (:main/:explore/:command/:timed/:spawn). Its
  # lifecycle capabilities are derived from LAUNCH_CAPS, not stored here.
  attr_reader :launch

  # A variant WITHIN its kind, naming an entry of config/tool_manifests.yml (nil = the
  # kind's own). The builder resolves it; nothing here reads the name.
  attr_reader :type

  # The instruction that started this job (a peer's mission; nil when nobody asked
  # for it). A JOB fact, not session text: a compaction that drops the spawning
  # tool-call leaves it readable by the roster and by agent.list.
  attr_reader :mission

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
    harness: nil,
    launch: nil,
    type: nil,
    mission: nil,
    worker: nil
  )
    raise ArgumentError, "unknown job kind: #{kind}" unless Job::KINDS.include?(kind)

    @id           = id
    @kind         = kind
    @registry     = registry
    @buffer       = buffer
    @event_queue  = EventQueue.new
    @dependencies = dependencies
    @requested_by = requested_by
    @harness      = harness
    @launch       = launch
    @type         = type
    @mission      = mission
    @requester_id = requested_by&.id
    @worker       = worker
    # NOTE CROSS-THREAD
    @status       = :pending
    # NOTE CROSS-THREAD
    @awaiting     = false
    # NOTE CROSS-THREAD
    @awaiting_kind = nil
    @peer_deliveries = 0
    # The peer-delivery counter is incremented on the SENDER's thread (deliver)
    # and decremented on THIS job's worker thread (take_*), and read by the main
    # thread (retention's live_peer?). A plain += across those threads can lose an
    # update, so every read/write of the count takes this lock.
    @deliveries_lock = Mutex.new
    # What THIS job asked each peer it started, keyed by the peer's id, so a
    # peer's answer arrives in this conversation labelled with the ask it answers
    # (see #note_asked / #delivery_text). Written by the tool that starts the peer
    # and read and cleared when this job claims the answer, all on this job's
    # worker thread.
    @peer_asks = {}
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

  # Re-link this job's requester AFTER construction. A resume rebuilds saved jobs
  # in arbitrary id order, so a child can be rebuilt before the parent it names;
  # the system owner (CLI#restore_jobs) links the saved edges once every job
  # exists. Sets both the live reference and the id it is read by
  # (#requester_id / agent.list's parent filter). +requested_by+ may be nil: a
  # recorded id that names no retained job is a dropped edge (the record's rule).
  def link_requester(requested_by)
    @requested_by = requested_by
    @requester_id = requested_by&.id
    self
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

  # Whether /retry would re-send THIS job's chain: a live job whose chain ends
  # unanswered. A finished job already delivered (or was closed) and a
  # mid-round job's in-flight request owns the chain, so neither is retryable.
  # The idle line's [retry?] hint, the /jobs status cell and the command itself
  # all read THIS one predicate, so no surface can advertise a retry the
  # command then refuses.
  def retryable?
    return false if finished? || running? || harness.nil?

    harness.session.pending?
  end

  # The capability row for this job's launch. A job with no launch (a legacy or
  # plain CLI job) falls back to DEFAULT_CAPS - a round's :done closes it, the
  # behavior every job had before Step B.
  def launch_caps
    LAUNCH_CAPS.fetch(@launch, DEFAULT_CAPS)
  end

  # Does a round's :done CLOSE the job? A conversable peer (agent.spawn) does
  # not: it stays open for another message and only an explicit close ends it,
  # so it never enters the finished/trim set by construction - which is why the
  # retention cap needs no conversable test (the reverted worker-liveness key
  # was the wrong discriminator).
  def closes_on_done?
    launch_caps[:closes_on_done]
  end

  # Hand a value to the requester WITHOUT closing this job - the delivery half of
  # #finish split out, so a conversable peer's answer still reaches its parent on
  # a round that does not close the job (finish() already does this when it closes).
  def deliver_to_requester(value)
    requested_by&.deliver(value, from: id)
  end

  # Record what THIS job asked a peer it started, so that peer's answer arrives
  # with the ask attached. An idle job answering a peer has no live turn to supply
  # the context, and a small model answers a bare peer line lazily (issue #612's
  # relay stub). Keyed by the sending job's id so a peer that answers several
  # times keeps the latest ask and a parent that started several peers labels each
  # answer with its own ask. Called by the tool that starts the peer.
  def note_asked(peer_id, ask)
    text = ask.to_s
    @peer_asks[peer_id] = text unless text.strip.empty?
  end

  # A worker round started on this job. A job a worker drives is NEVER
  # :finished: its turn's :done only ends the TURN, and the job stays open for
  # the next submit (an aborted turn included). Only an explicit #finish - a
  # job with no live worker, or one closed on purpose - ends the JOB and lets
  # the registry drop it.
  # The claim is only made when a LIVE WORKER owns the job: a :running with no
  # live worker is the stuck-resume shape - a turn nothing can ever end. A
  # main-thread poster whose target has no reader must not mark it live; the
  # submit stays queued for whoever drives the job next.
  def mark_running
    @status = :running
    reopen
  end

  # Re-open a job whose worker round ENDED, so the same worker can take the
  # next turn. Only a finished job re-opens, and only while a live worker still
  # owns it: that is what keeps Job#finish's retain rule meaningful for a job
  # nobody is driving anymore.
  # #mark_running routes through it, so a finished-but-driven job re-opens
  # before the :running claim lands.
  def reopen
    @status = :running if @status == :finished && @worker&.alive?
    @status
  end

  # End the round's claim (#823): the worker that placed it with #mark_running
  # releases it here - same thread, before the round's :done is published - so
  # a reader that sees a round's end never sees a claim the round no longer
  # holds. A finished job is never re-opened: reopen belongs to #mark_running.
  def release_running
    @status = :pending if @status == :running
    @status
  end

  # Ask THIS job to write its own session. The ask is a queue event, never a
  # flag: the main thread may only post, and the worker decides when to act on
  # it. A job with no harness has no session of its own to write, so the ask is
  # dropped rather than queued.
  def request_save
    return nil unless @harness

    event_queue.post(QueuedEvent.build(kind: :save, job_id: id))
  end

  # The chain of a job that has just ended must reach disk without waiting for
  # the exit save: the save heartbeat never re-asks a finished job (#665) and
  # auto-save OFF leaves a one-off no other mid-run writer (#674). It is routed
  # exactly as SystemSaver#save_run routes a save: a worker with a ROUND running
  # is mutating its chain, so it gets the ask and writes on its own thread; a
  # parked or missing worker mutates nothing, so THIS thread writes it. A failed
  # write is reported, never fatal - the exit save still covers the job.
  def save_finished_chain
    return nil unless @harness

    return request_save if @worker&.turn_live?

    # A stand-in harness has no session manager (Job#attach_harness), so there is
    # no chain of its own to write.
    manager = @harness.respond_to?(:session_manager) ? @harness.session_manager : nil
    return nil if manager.nil?

    manager.save_job_session
    @registry.logger.info("job #{id} saved (finish)")
    nil
  rescue StandardError => e
    @registry.logger.warn("job #{id} finish save failed: #{e.class}: #{e.message}")
    nil
  end

  # A resumed run restores a job's SAVED status, but :running is a claim about
  # a live worker round and a resume has no live rounds - the saved :running is
  # what the previous run's save left behind. Restoring it made the job
  # look busy forever: the loop drained a turn nothing could ever end, and the
  # status line froze at "N background job(s) working". :interrupted (a save's
  # record of a claim no round backs) and the legacy :running both restore as
  # :pending: the honest form of "this work can be re-run". :finished stays
  # real - Job#finish already ran in that run.
  def restore_status(status)
    symbol = status.to_sym
    return nil unless Job::STATUSES.include?(symbol)

    symbol = :pending if symbol == :running || symbol == :interrupted
    @status = symbol
  end

  def awaiting?
    @awaiting
  end

  # What the job asked for and is waiting on. The STATUS LINE keys its
  # action-needed marker on this, not on #awaiting?: a request that is not a
  # dialog is not something a person has to answer (issue #753).
  def awaiting_kind
    @awaiting_kind
  end

  def awaiting_dialog?
    @awaiting && @awaiting_kind == :dialog
  end

  # +kind+ names the request being awaited (Worker#request passes its type) and
  # is cleared with the wait, so a finished request never leaves a stale kind.
  def mark_awaiting(value = true, kind: nil)
    @awaiting = value
    @awaiting_kind = value ? kind : nil
    value
  end

  # The submits this job's queue is HOLDING: a submit the worker parked because
  # a round was live (Worker#dispatch), and a value a peer delivered that no
  # reader has claimed yet. ONE claim point reads them - TurnRunner, at the live
  # turn's request boundary, and the queue's arrival order is what it hands
  # back. A held delivery arrives as the text the model reads, labelled with
  # the SENDING job so a turn can tell which peer answered.
  # Each entry is [text, kind]: kind :note is the user's own line, :peer is
  # another agent's message - the turn injects them under different headers.
  def take_held_notes
    event_queue.admit_arrived
    held = staged_held
    @deliveries_lock.synchronize do
      @peer_deliveries -= held.count { |event| event.kind == :deliver }
    end
    notes = held.filter_map do |event|
      event.kind == :submit ? [event.payload, :note] : peer_message_for(event)
    end
    event_queue.drop_staged(held)
    notes
  end

  # The held DELIVERIES alone - the claim an IDLE job's worker uses. A turn
  # claims everything at once (#take_held_notes), but a worker with no live turn
  # must not swallow a submit the user typed: that submit is a TURN of its own
  # and keeps its place in arrival order. This takes only what a peer sent.
  # Returns the same [text, kind] pairs, all of kind :peer.
  def take_peer_messages
    event_queue.admit_arrived
    held = event_queue.snapshot.select { |event| event.kind == :deliver }
    return [] if held.empty?

    @deliveries_lock.synchronize { @peer_deliveries -= held.size }
    texts = held.filter_map { |event| peer_message_for(event) }
    event_queue.drop_staged(held)
    texts
  end

  # The held deliveries of +job_ids+ - the in-turn PEEK (jobs.await, #773):
  # admit arrivals, then the first staged :deliver each job left, keyed by job
  # in arrival order, WITHOUT consuming. A delivery already held IS a result,
  # and a job that finished and was dropped from the registry still left its
  # answer here - so the tool validates its ids against this before any lookup.
  def peek_deliveries_from(job_ids)
    event_queue.admit_arrived
    staged_deliveries_from(job_ids)
  end

  # Block the CALLING thread until the set's deliveries arrive on THIS job's
  # queue, or +timeout+ seconds pass, and CLAIM them. +all+ false returns the
  # FIRST delivery among the set - the others stay staged; true waits for every
  # job and returns its first delivery each. Held deliveries count as arrived,
  # so an already-covered set returns at once. The caller is the job's own
  # worker thread (the jobs.await tool runs there), so it may admit the queue
  # itself - the window belongs to that thread alone - and the blocking
  # #admit_next is what wakes it; a sleep loop would never see arrivals. The
  # admit is BOUNDED to DEFAULT_POLL_TIMEOUT, the worker's idle cadence (a
  # bounded pop is what lets an abort's StopSignal raise land between
  # iterations), so the deadline is rechecked every tick.
  # A member that can NEVER deliver is not waited for to the deadline: gone
  # from the run, or finished (finish is terminal for deliveries). Returns
  # {deliveries: {job_id => claimed event}, gone: [ids], finished: [ids]} -
  # a payload may legitimately be nil; the dead lists are filled only on a
  # dead exit, so a timeout carries empty ones.
  def await_deliveries(job_ids, all:, timeout:)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      event_queue.admit_arrived
      found = staged_deliveries_from(job_ids)
      if all ? found.size == job_ids.size : !found.empty?
        claimed = all ? found : found.take(1).to_h
        return { deliveries: claim_deliveries(claimed), gone: [], finished: [] }
      end

      missing = job_ids - found.keys
      gone, finished = dead_split(missing)
      dead = gone.size + finished.size

      if all ? dead.positive? : dead == missing.size
        return { deliveries: claim_deliveries(found), gone:, finished: }
      end

      left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if left <= 0
        return { deliveries: claim_deliveries(found), gone: [], finished: [] }
      end

      event_queue.admit_next(timeout: [left, DEFAULT_POLL_TIMEOUT].min)
    end
  end

  # The keep-open test a retention rule reads: a delivery this job RECEIVED that
  # nobody has injected yet, plus a RESULT it OWES that has not been injected.
  # Either way the conversation still needs this job. Counted on the job rather
  # than off the staged window: that window belongs to this job's worker thread
  # and retention is a main-thread act.
  def pending_peer_deliveries
    @deliveries_lock.synchronize { @peer_deliveries }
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

  # Close the job and hand its result to whoever asked for it. The requester is
  # named by ID, not by a live Job reference: a job the registry has already
  # dropped must still be answerable, and a peer that keeps talking must not be
  # held open by a finished child's edge.
  def finish(result = nil)
    return nil if finished?

    @status = :finished
    @result = result
    # The result is a delivery like any other. It is counted on the RECEIVING
    # job, and that job stays retained while it is unread: the rule is stated
    # where the value sits, so a requester that was already dropped simply has
    # no one left to read it and nothing keeps the child alive forever.
    # (doc/task_model_design.md, keep-open lifecycle)
    requested_by&.deliver(result, from: id)
    # The ended chain must not wait for the exit save (#674); routed like
    # SystemSaver#save_run, so the write is done by the time finish returns.
    save_finished_chain
    registry.retain(self)
    # An ended job must not leave its own open peers running: cascade-close them
    # (recursively, via the drain), so a closed or finished job never orphans its
    # sub-tree and nobody cleans up stuck agents by hand. Posting is lock-free, so
    # it stays off #retain's writer lock. The foreground job is the exception:
    # for it a finish is the end of a TURN, not of the job - it reopens for the
    # next prompt - so closing it must not tear down the conversable peers it
    # started the instant that turn ends.
    registry.close_open_children(id) unless registry.foreground?(id)
    result
  end

  def interrupt
    respond(Job::INTERRUPTED_ANSWER) if awaiting?
  end

  # Retire a job the registry is dropping: its worker thread ends and its
  # harness is released. A dropped job stays in the registry's retain list
  # until the trim removes it, so without this its worker thread outlives the
  # job that names it (the exit save's stop_all_workers would still reach it),
  # and its harness keeps a live reference to the run. The thread is the
  # resource; the harness is the memory. Main thread only.
  def retire
    @worker&.stop
    @worker = nil
    @harness = nil
    self
  end

  # Stop a closed peer's worker thread WITHOUT releasing its harness. agent.close
  # uses this: the thread must end now (so a later send cannot re-open the peer -
  # #reopen only fires while a live worker owns the job), but a closed peer is a
  # finished job the roster keeps under the cap, and its per-agent stats stay
  # readable until trim - just like every other finished job. #retain snapshots
  # those stats into a history entry and then calls #retire, the only place the
  # harness is released. Releasing it here instead left a kept-but-closed peer
  # showing blank model/reasoning/context in /jobs history. (issue #618)
  def stop_worker
    @worker&.stop
    @worker = nil
    self
  end

  # A value delivered TO this job (a dialog answer, a finished dependency's
  # result). A text submit from main is NOT delivered here: it goes through
  # #submit whatever this job's state is, so nothing has to decide whether the
  # text is a prompt or a note.
  # +from+ names the sending job and +correlation+ the ask this value answers:
  # both ride to the consumer so a conversation can route a reply to its ask.
  def deliver(value, from: nil, correlation: nil)
    event_queue.post(
      QueuedEvent.build(
        kind: :deliver,
        job_id: id,
        payload: value,
        from: from || @requester_id,
        correlation:))
    # Counted here rather than read off the staged window: the window belongs to
    # this job's worker thread and the retention rule is a main-thread reader.
    @deliveries_lock.synchronize { @peer_deliveries += 1 }
    value
  end

  # The ONE verb a submit from main uses. The worker decides what it becomes.
  def submit(text)
    event_queue.post(QueuedEvent.build(kind: :submit, job_id: id, payload: text))
    text
  end

  def inbox_empty?
    event_queue.inbox_empty? && event_queue.staged_size.zero?
  end

  # The job's own value reader: admit arrivals until one carries a QUEUED VALUE
  # and hand its payload back. A round or control event is NOT a value - it
  # stays staged for the worker's dispatcher, which owns this queue's staged
  # window, so the reader moves past it instead of returning it.
  # A LIVE turn never uses it: its request boundary claims a held delivery as a
  # message (#take_held_notes). This is the reader for a job that has no turn to
  # claim with - a main-thread poll over a finished peer's answer.
  def take_value(timeout = DEFAULT_POLL_TIMEOUT)
    loop do
      event = event_queue.admit_next(timeout:)
      return nil if event.nil?

      value = value_of(event)
      return value unless value.nil?

      timeout = 0
    end
  end

  def to_s
    "job ##{id} #{kind} #{status}"
  end

  private

  # The staged events this claim point owns, in arrival order: the submits the
  # worker parked and the peer answers nobody has read yet.
  def staged_held
    # The admit is what moves an arrival into the staged window; a delivery
    # posted by another thread is only visible here once admitted.
    event_queue.admit_arrived
    event_queue.snapshot.select { |event|
      event.kind == :submit || event.kind == :deliver
    }
  end

  # The first staged :deliver per job in +job_ids+, keyed by job in arrival
  # order. A raw value in the queue (take_value's domain) has no sender and
  # is never a claim.
  def staged_deliveries_from(job_ids)
    found = {}
    event_queue.snapshot.each do |event|
      next unless event.respond_to?(:kind) && event.kind == :deliver
      next unless event.respond_to?(:from) && job_ids.include?(event.from)

      found[event.from] ||= event
    end
    found
  end

  # The missing jobs that can NEVER deliver, split into gone (the registry no
  # longer knows them) and finished (finish is terminal for deliveries: the
  # result posted with it, and no round runs on a finished job again). An
  # event still in the inbox is not admitted yet, so a death in that instant
  # is not final either: the next tick admits it and a delivery wins over
  # the verdict.
  def dead_split(missing)
    return [[], []] unless event_queue.inbox_empty?

    gone = []
    finished = []
    missing.each do |id|
      target = @registry.job(id)
      if target.nil?
        gone << id
      elsif target.finished?
        finished << id
      end
    end
    [gone, finished]
  end

  # Take the claimed events out of the window and out of the count - the pair
  # #take_peer_messages performs for every delivery it claims - and hand them
  # back keyed by job.
  def claim_deliveries(events)
    events.each_value { |event| consume_delivery(event) }
    events
  end

  # Take the claimed event out of the window and out of the count - the pair
  # #take_peer_messages performs for every delivery it claims - and consume the
  # ask it answers.
  def consume_delivery(event)
    event_queue.drop_staged([event])
    @deliveries_lock.synchronize { @peer_deliveries -= 1 }
    @peer_asks.delete(event.from)
  end

  # The text a held delivery becomes in the receiving conversation: the sender
  # is named so a model can tell which peer answered.
  def delivery_text(event)
    sender = event.from.nil? ? "unknown job" : "job ##{event.from}"
    ask = event.from.nil? ? nil : @peer_asks[event.from]
    if event.payload.nil?
      # A nil payload is a close or an empty round, never an answer: labelling
      # it "answering" made an empty close read as a truncated reply (#710).
      return "#{PEER_MESSAGE_PREFIX} (#{sender}, closed without answering: #{ask})"
    end

    label = ask.nil? ? sender : "#{sender}, answering: #{ask}"
    "#{PEER_MESSAGE_PREFIX} (#{label}): #{event.payload}"
  end

  # A held delivery -> the [text, :peer] pair it is injected as, or nil when it
  # is dropped. Claiming a delivery consumes the ask it answers, so a later
  # close cannot borrow the stale label (#710).
  def peer_message_for(event)
    return nil unless delivery_owed?(event)

    text = delivery_text(event)
    @peer_asks.delete(event.from)
    [text, :peer]
  end

  # Is this held delivery one the conversation is owed? A value always is; a
  # nil payload is a close or an empty round, owed only while an ask stands -
  # an unowed close injected spent a whole parent turn to say nothing (#710).
  def delivery_owed?(event)
    return true unless event.payload.nil?

    !@peer_asks[event.from].nil?
  end

  # The value a queued event carries, or nil when it is not a value at all
  # (a submit, a block or a control signal).
  def value_of(event)
    return event unless event.respond_to?(:kind)

    event.payload if event.kind == :deliver
  end
end
