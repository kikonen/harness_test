# frozen_string_literal: true

require_relative "../queued_event"

# The peer-delivery protocol a Job runs for its inbox: how a value another job
# posts (a finished result, a peer's answer, a dialog reply) is counted, held,
# claimed and turned into the text the receiving conversation reads, and how the
# ask ledger labels each answer with the question it answers. One instance per
# job, built by Job#initialize; the job's delivery verbs delegate here. Design:
# doc/task_model_design.md.
class Job
  # One job's delivery state and rules. Reached only through the job's
  # delegating verbs; the queue and the registry are the job's, and +job+ stays
  # reachable for the id and the requester id the verbs read LIVE (a resume
  # re-links the requester after construction, so neither is cached here).
  class Delivery
    def initialize(job)
      @job = job
      @event_queue = job.event_queue
      @registry = job.registry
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

    # The submits this job's queue is HOLDING: a submit the worker parked because
    # a round was live (Worker#dispatch), and a value a peer delivered that no
    # reader has claimed yet. ONE claim point reads them - TurnRunner, at the live
    # turn's request boundary, and the queue's arrival order is what it hands
    # back. A held delivery arrives as the text the model reads, labelled with
    # the SENDING job so a turn can tell which peer answered.
    # Each entry is [text, kind]: kind :note is the user's own line, :peer is
    # another agent's message - the turn injects them under different headers.
    def take_held_notes
      @event_queue.admit_arrived
      held = staged_held
      @deliveries_lock.synchronize do
        @peer_deliveries -= held.count { |event| event.kind == :deliver }
      end
      notes = held.filter_map do |event|
        event.kind == :submit ? [event.payload, :note] : peer_message_for(event)
      end
      @event_queue.drop_staged(held)
      notes
    end

    # The held DELIVERIES alone - the claim an IDLE job's worker uses. A turn
    # claims everything at once (#take_held_notes), but a worker with no live turn
    # must not swallow a submit the user typed: that submit is a TURN of its own
    # and keeps its place in arrival order. This takes only what a peer sent.
    # Returns the same [text, kind] pairs, all of kind :peer.
    def take_peer_messages
      @event_queue.admit_arrived
      held = @event_queue.snapshot.select { |event| event.kind == :deliver }
      return [] if held.empty?

      @deliveries_lock.synchronize { @peer_deliveries -= held.size }
      texts = held.filter_map { |event| peer_message_for(event) }
      @event_queue.drop_staged(held)
      texts
    end

    # The held deliveries of +job_ids+ - the in-turn PEEK (jobs.await, #773):
    # admit arrivals, then the first staged :deliver each job left, keyed by job
    # in arrival order, WITHOUT consuming. A delivery already held IS a result,
    # and a job that finished and was dropped from the registry still left its
    # answer here - so the tool validates its ids against this before any lookup.
    def peek_deliveries_from(job_ids)
      @event_queue.admit_arrived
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
        @event_queue.admit_arrived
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

        @event_queue.admit_next(timeout: [left, DEFAULT_POLL_TIMEOUT].min)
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

    # A value delivered TO this job (a dialog answer, a finished dependency's
    # result). A text submit from main is NOT delivered here: it goes through
    # #submit whatever this job's state is, so nothing has to decide whether the
    # text is a prompt or a note.
    # +from+ names the sending job and +correlation+ the ask this value answers:
    # both ride to the consumer so a conversation can route a reply to its ask.
    def deliver(value, from: nil, correlation: nil)
      @event_queue.post(
        QueuedEvent.build(
          kind: :deliver,
          job_id: @job.id,
          payload: value,
          from: from || @job.requester_id,
          correlation:))
      # Counted here rather than read off the staged window: the window belongs to
      # this job's worker thread and the retention rule is a main-thread reader.
      @deliveries_lock.synchronize { @peer_deliveries += 1 }
      value
    end

    private

    # The staged events this claim point owns, in arrival order: the submits the
    # worker parked and the peer answers nobody has read yet.
    def staged_held
      # The admit is what moves an arrival into the staged window; a delivery
      # posted by another thread is only visible here once admitted.
      @event_queue.admit_arrived
      @event_queue.snapshot.select { |event|
        event.kind == :submit || event.kind == :deliver
      }
    end

    # The first staged :deliver per job in +job_ids+, keyed by job in arrival
    # order. A raw value in the queue (take_value's domain) has no sender and
    # is never a claim.
    def staged_deliveries_from(job_ids)
      found = {}
      @event_queue.snapshot.each do |event|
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
      return [[], []] unless @event_queue.inbox_empty?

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
      @event_queue.drop_staged([event])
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
  end
end
