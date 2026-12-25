# frozen_string_literal: true

require_relative "agent_stats"
require_relative "output_buffer"
require_relative "job"
require_relative "worker"

# The flat job list, the ONE fan-in INBOX every job and worker pushes its events
# into (the ordering across jobs is that inbox's FIFO order), and the executor:
# a turn is AWAITED here rather than run in place by a caller.
# Design: doc/task_model_design.md.
class JobRegistry
  # Same timeout as the drain loop, so a poll costs the same everywhere.
  DEFAULT_POLL_TIMEOUT = 0.1

  # Refusal raised from #spawn_job when a spawn would nest deeper than the cap.
  # The agent tools rescue it and answer the model, rather than crashing the round.
  class NestingLimitError < StandardError; end

  # The deepest a spawned job may sit under its requester (the main job is depth
  # 0). A peer is offered the launcher tools only while it sits under this cap
  # (see #may_spawn?); spawn_job raises past it, so a model-reasoning loop cannot
  # nest itself without bound. Overridable by the config 'max_spawn_depth' key.
  # (issues #520, #631)
  DEFAULT_MAX_SPAWN_DEPTH = 3

  # A finished job that has left @jobs (trimmed past the retention cap), kept as a
  # lightweight record so the roster can still name it instead of silently losing
  # it (issue #618). Holds no harness - that was retired with the job - so the
  # per-agent stats (model / reasoning / context) are read out here, at trim
  # time, while the harness is still attached, and kept for the history listing.
  # The bounded replay window is snapshotted the same way (issue #755), so /replay
  # can still name a trimmed job after its buffer dies with the job.
  # depth is the same nesting depth the live roster shows, captured at trim (the
  # parent may itself be trimmed later, so it cannot be recomputed after the fact).
  HistoryEntry = Struct.new(
    :id,
    :kind,
    :launch,
    :requester_id,
    :status,
    :mission,
    :model,
    :reason,
    :ctx,
    :depth,
    :replay_tail) do
    def self.from_job(job, depth, replay_tail = [])
      harness = job.harness
      new(
        job.id,
        job.kind,
        job.launch,
        job.requester_id,
        job.status,
        job.mission,
        AgentStats.model_of(harness),
        AgentStats.reason_of(harness),
        AgentStats.ctx_of(harness),
        depth,
        replay_tail)
    end
  end

  attr_reader :max_memory, :max_saved, :tasks_kept, :jobs, :history, :next_id
  attr_reader :settings, :logger

  def initialize(
    max_memory: OutputBuffer::DEFAULT_MAX_MEMORY,
    max_saved: OutputBuffer::DEFAULT_MAX_SAVED,
    tasks_kept: nil,
    settings: nil,
    next_id: 0,
    max_spawn_depth: DEFAULT_MAX_SPAWN_DEPTH,
    logger:
  )
    @max_memory = max_memory
    @max_saved  = max_saved
    @tasks_kept = tasks_kept
    @max_spawn_depth = max_spawn_depth
    @inbox      = Thread::Queue.new
    @jobs       = []
    # Finished jobs trimmed past the cap leave @jobs but stay here (bounded, run-
    # only) so agent.list / /jobs can still name them (issue #618).
    @history    = []
    # The job list is SHARED MUTABLE STATE: read by the main drain on every event
    # AND written by the main thread (add/retain/remove) AND - via agent.spawn -
    # by a job's worker thread. It is copy-on-write: writers replace @jobs with a
    # NEW array under @jobs_lock (so two writers cannot clobber each other), while
    # readers take the current array reference and iterate that stable snapshot,
    # so no read needs a lock and no reader can see a half-applied mutation.
    @jobs_lock  = Mutex.new
    @next_id    = next_id
    @logger = logger
    @foreground = nil
    @settings = settings
    # The run's job builder (HarnessFactory), injected by its owner. A job that
    # starts another job asks the registry for it - the registry is the run's
    # job list, so it is the one place allowed to add one, and no tool ever
    # assembles a Harness.
    @job_factory = nil
  end

  attr_accessor :job_factory

  # Start a job of +kind+ for +requester+ and hand back its handle. The registry
  # is the only place that adds a job, so a running job can ask for a peer
  # without owning a factory. Returns nil when the run has no builder (a
  # registry built without the CLI).
  #
  # The work is posted as a :task round on the new job's OWN worker: the
  # requester's turn keeps running while the peer reads, and the round's return
  # value is what the worker's :done hands back here - the registry finishes the
  # job with it, and Job#finish delivers it into the requester's inbox. +launch+
  # names how the job was started (:explore one-off, :spawn conversable peer) so
  # its lifecycle capabilities are fixed at launch. The task block is called
  # WITH the new job: the round can start the instant it is posted, before this
  # method returns, so a task that needs the handle takes it from its argument
  # and never from a captured local (issue #825).
  # +type+ is not a lifecycle row either: it picks the tools and grants the peer is
  # BUILT with, so it rides along to the builder and changes nothing here.
  # +mission+ is the instruction that starts the peer: it rides to the JOB, so the
  # roster and agent.list can still name the ask once the chain that carried the
  # tool-call is compacted away.
  def spawn_job(kind:, requester:, launch: nil, type: nil, mission: nil, &task)
    return nil if @job_factory.nil?

    # Nesting guard at the single spawn choke point: a job may not be created
    # deeper than the cap under its requester. See DEFAULT_MAX_SPAWN_DEPTH - today
    # only the main job has the spawn tools so this never fires; it is the floor for
    # a future peer-to-peer API. (issue #520)
    if depth_of(requester) + 1 > @max_spawn_depth
      message = "a sub-agent started by job ##{requester.id} would exceed the " \
        "nesting limit (max depth #{@max_spawn_depth})"
      raise NestingLimitError, message
    end

    job = @job_factory.add_harness_job(
      kind:, requested_by: requester, launch:, type:, mission:)
    # The job rides the call, not a captured local: the round can run the
    # instant it is posted, before spawn_job returns (issue #825).
    job.worker.submit_block(kind: :task, block: -> { task.call(job) })
    job
  end

  # The nesting depth of +job+: the number of edges up to the root job that has no
  # requester (the main job is depth 0). A dangling parent edge (a trimmed/dropped
  # requester) ends the walk, so a saved run whose ancestor was trimmed does not
  # count phantom depth. The walk is bounded, so a malformed cycle cannot hang it.
  def depth_of(job)
    depth = 0
    cursor = job
    while cursor && (parent_id = cursor.requester_id)
      cursor = job(parent_id)
      break if cursor.nil?

      depth += 1
      break if depth > @max_spawn_depth
    end
    depth
  end

  # Whether +job+ may start another peer under the cap: exactly the allowance
  # spawn_job enforces (one level deeper stays within max_spawn_depth). HarnessFactory
  # grants the JobRegistry - and so offers the agent.* launcher tools - only when
  # this is true, so a job sitting at the cap never sees tools it could not use.
  # (#520, #631)
  def may_spawn?(job)
    depth_of(job) + 1 <= @max_spawn_depth
  end

  def add_job(
    kind:,
    dependencies: [],
    requested_by: nil,
    launch: nil,
    harness: nil,
    type: nil,
    mission: nil,
    id: nil
  )
    job = nil
    @jobs_lock.synchronize do
      # next_id is assigned under the lock so two concurrent adds - a worker
      # thread (agent.spawn) and the main drain - never take the same id.
      job_id = id || @next_id
      # An explicit id (a rebuilt saved job) keeps next_id ahead of every id in use.
      @next_id = job_id + 1 if job_id >= @next_id
      job = Job.new(
        id: job_id,
        kind:,
        registry: self,
        buffer: OutputBuffer.new(max_memory:, max_saved:),
        dependencies:,
        requested_by:,
        launch:,
        type:,
        mission:,
        harness:)
      # Copy-on-write: a NEW array, so a reader mid-iteration on the old array is
      # never disturbed by this append.
      @jobs = @jobs + [job]
      @foreground = job.id if @foreground.nil?
    end
    job
  end

  def job(id)
    @jobs.find { |j| j.id == id }
  end

  def <<(event)
    @inbox << event
    event
  end

  def poll(timeout = DEFAULT_POLL_TIMEOUT)
    @inbox.pop(false, timeout:)
  rescue ThreadError
    nil
  end

  def inbox_empty?
    @inbox.empty?
  end

  def worker_for(job)
    worker = Worker.new(registry: self, job:, logger:)
    # A worker needs its harness and nothing else: the console, the renderer,
    # the spinner and the note editor belong to the MainLoop.
    worker.prepare(harness: job.harness)
    worker.start
  end

  # -- Input events -----------------------------------------------------------

  # A submit is routed as ONE :submit event to the target job's queue. This
  # names the target and nothing else: it does NOT ask whether a turn is live,
  # because the worker decides that from its own state (idle -> a turn,
  # running -> a held steering submit).
  def route_input(job_id, text)
    target = job(job_id)
    return nil if target.nil?

    target.submit(text.to_s)
  end

  def record(event)
    return nil if event.nil?

    target = job(event[:job])
    return nil if target.nil?

    # :done carries a round's result. Whether it CLOSES the job is the launch
    # capability (Job#closes_on_done?), never a guess from status.
    if event[:type] == :done
      # A :relay round is an idle job answering a peer - not a completion, so the
      # job never closes on it. A job that keeps a conversation open sends the
      # reply back to the peer it is answering (a foreground relay has no
      # requester, so deliver_to_requester is a no-op there).
      if event[:round] == :relay
        target.deliver_to_requester(event[:result]) unless target.closes_on_done?
        return nil
      end

      # A one-off job's round answer finishes it (deliver to requester + close),
      # EXCEPT for the foreground job: it is the run's live, drivable agent
      # (main, or a job switched/added to the foreground) and a round's :done ends
      # its TURN, not the JOB, so it stays in the live roster for the next prompt
      # and only an explicit close ends it. The :running the ended turn left is
      # already gone: the round's ensure released it before its :done was
      # published (#823).
      if target.closes_on_done?
        return nil if foreground?(target.id)

        return target.finish(event[:result])
      end

      # A stays-open peer (agent.spawn): deliver the round's answer to the
      # requester so the reply lands, but keep the job open for the next message.
      target.deliver_to_requester(event[:result])
      return nil
    end

    # :close is the parent's explicit-close request (agent.close). It is handled
    # HERE, on the main thread the drain loop runs record on, so finishing the
    # job (retain mutates @jobs) and stopping its worker (ends another thread)
    # - both main-only acts - never race that drain. finish hands the requester
    # the nil close; stop_worker ends the peer's worker thread at once (a later
    # send cannot re-open it) but keeps its harness, so the closed peer keeps
    # readable stats while the roster retains it - the harness is released at
    # trim, the same point a history entry snapshots them. (issue #618)
    if event[:type] == :close
      target.finish(nil)
      target.stop_worker
      return nil
    end

    return nil if Job::CONTROL_TYPES.include?(event[:type])

    entry = target.buffer.put(
      type: event[:type],
      origin: event[:origin],
      content: event[:content],
      mode: event[:mode])
    # The window is the buffer's own limit (max_saved), so it belongs with the
    # store and not with whoever happens to render the event.
    target.buffer.keep_window
    entry
  end

  def tick(timeout = DEFAULT_POLL_TIMEOUT)
    event = poll(timeout)
    record(event)
    event
  end

  # -- Foreground -------------------------------------------------------------

  # The id, not the buffer, is what the session remembers, so a resumed run can
  # restore which buffer was active.
  attr_reader :foreground

  def foreground=(id)
    raise ArgumentError, "job ##{id} is not retained" if job(id).nil?

    # All @foreground writes (here and add_job's default) take the lock.
    @jobs_lock.synchronize { @foreground = id }
  end

  def foreground?(id)
    @foreground == id
  end

  def resumable_job_ids(saved_entries)
    Array(saved_entries).filter_map do |entry|
      id = entry.is_a?(Hash) ? (entry[:id] || entry["id"]) : entry
      id if job(id)
    end
  end

  def foreground_job
    job(@foreground)
  end

  def foreground_buffer
    foreground_job.buffer
  end

  def any_job_has_session_state?
    @jobs.any? { |job| job.harness && !job.harness.session.empty? }
  end

  # -- Run record -------------------------------------------------------------
  #
  # The run record is the FOREGROUND job's buffer, and the registry - not the
  # per-LLM turn engine - is its owner. Main-thread only. max_saved 0 is the
  # disable: records nothing.

  def record_user_prompt(text, job: nil)
    record_report(type: :user, origin: :user, content: text.to_s, job:)
  end

  def record_report_output(type:, origin:, content:, job: nil)
    record_report(type:, origin:, content:, job:)
  end

  def replay_tail_for_save
    return [] if @max_saved.zero?

    Array(foreground_buffer.replay_tail(@max_saved)).map(&:to_h)
  end

  def replay_tail_for_job(job_id)
    job = job(job_id)
    job ? tail_snapshot(job) : []
  end

  def restore_replay_tail(entries, job: nil)
    return if @max_saved.zero?

    target = job.nil? ? foreground_job : self.job(job)
    return if target.nil?

    return unless target.buffer.replay_tail.empty?

    target.buffer.restore(entries)
  end

  # -- Inbox routing ----------------------------------------------------------

  def answer(id, value)
    target = job(id)
    return nil if target.nil?

    target.deliver(value)
  end

  def request_save(job_id)
    target = job(job_id)
    return nil if target.nil?

    target.request_save
  end

  # -- Retention (tasks_kept) -------------------------------------------------

  # The history record of a job the registry trimmed, nil when the id was never
  # in this run or rolled off the bounded list. The record carries the replay
  # tail snapshotted at trim, so /replay can still name a trimmed job (#755).
  def history_entry(id)
    @history.find { |h| h.id == id }
  end

  def retain(job)
    # 0 is the explicit keep-all setting - the drop rule below trims all at 0.
    return job if @tasks_kept.nil? || @tasks_kept.zero?

    dropped = []
    @jobs_lock.synchronize do
      finished = @jobs.select(&:finished?)
      # A CONVERSABLE job is never :finished (record never closes it on its own
      # :done), so it is never in this `finished` set and never a trim candidate -
      # that is why retention needs no conversable/liveness test here: the launch
      # decision keeps it out of the set by construction (the wrong key, tried and
      # reverted, was a worker-liveness predicate).
      # A finished job that still owes a delivery to someone is a LIVE peer: it
      # answered one ask and is kept for the next. Dropping it would strand the
      # value it posted and trim a conversant mid-conversation.
      # The owed result is counted where it sits: the requester's own queue. A
      # finished child whose answer nobody has injected yet is not trimmable.
      droppable = finished.reject { |j| j.id == @foreground || live_peer?(j) }
      drop = finished.size - @tasks_kept
      if drop.positive?
        dropped = droppable.first(drop)
        # Replaces the old silent drop: a finished job leaving @jobs becomes a
        # lightweight history record (bounded at tasks_kept, oldest evicted), so
        # past the cap finished jobs are still named by the roster (issue #618).
        dropped.each do |j|
          @history << HistoryEntry.from_job(j, depth_of(j), tail_snapshot(j))
        end
        @history = @history.last(@tasks_kept)
        @jobs = @jobs - dropped
      end
    end
    # Retire OUTSIDE the lock: Worker#stop reads the job list (answer_owed_requests)
    # and ends another thread - keep both off the writer lock to avoid reentry.
    dropped.each(&:retire)
    # A trimmed job that still had OPEN children would orphan them; cascade the
    # teardown the same way an explicit close does. (issue #608)
    dropped.each { |j| close_open_children(j.id) }
    job
  end

  # A job is a live peer while a value delivered TO it is still unclaimed - a
  # finished child's answer the turn has not injected yet counts, because the
  # value sits in the receiving queue - or while it is waiting for one.
  def live_peer?(job)
    job.pending_peer_deliveries.positive? || job.awaiting?
  end

  # When a job ends (closed, retired at trim, or removed), any peer it started
  # that is still OPEN is orphaned: its requester is gone and nothing will ever
  # close or message it. Cascade the teardown - post a :close for each such child
  # so the drain closes it, and its own open children recurse the same way (close
  # runs through #record, which calls this again). Cooperation is not required:
  # the child's close stops its worker mid-round if needed. This is what makes
  # stuck/orphaned agents self-cleaning, so no job outlives the job that started
  # it and nobody has to clean up the sub-tree by hand. (issue #608)
  def close_open_children(parent_id)
    Array(@jobs).each do |child|
      next unless child.requester_id == parent_id && !child.finished?

      child.push_event(type: :close)
    end
  end

  # Take one job off @jobs; the disk half is SystemSaver#remove_job's.
  def remove_job(job)
    return nil if job.nil?

    # Orphan reaping for an explicit removal too: close the removed job's open
    # children before its edge disappears, so deleting a parent does not strand
    # its peers. (issue #608)
    close_open_children(job.id)
    job.retire
    @jobs_lock.synchronize { @jobs = @jobs - [job] }
    job
  end

  def to_s
    "registry: #{@jobs.map(&:to_s).join(', ')} (foreground job ##{@foreground})"
  end

  private

  # The bounded replay window a save writes, read off a job's live buffer. At
  # trim this is snapshotted into the HistoryEntry, so the record outlives the
  # buffer that dies with the retired job (issue #755).
  def tail_snapshot(job)
    return [] if @max_saved.zero?

    Array(job.buffer&.replay_tail(@max_saved)).map(&:to_h)
  end

  def record_report(type:, origin:, content:, job: nil)
    return if @max_saved.zero?

    target = job || foreground_job
    # An explicit +job+ may name an unretained id; the foreground never is.
    return if target.nil?

    # Written here because the caller is the main thread (the only writer of
    # every job buffer). Not the event queue: nothing drains that queue once the
    # turn that owns it has ended, so an entry posted from a command would never
    # reach a buffer or a save.
    target.buffer.put(type:, origin:, content:)
    target.buffer.keep_window
  end
end
