# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "system_record"
require_relative "atomic_write"

# Writes a whole layered system once - each job's conversation, system.json and
# each job's replay.json - from the registry the system's owner holds, so a
# per-job SessionManager never assembles a file it does not own. It is also the
# read side of the same layered record: a resume restores job state through it.
# Design: doc/session_layers_design.md.
class SystemSaver
  attr_reader :logger

  def initialize(
    locator,
    registry,
    settings:,
    logger:
  )
    @locator  = locator
    @record   = SystemRecord.new(registry, settings:, logger:)
    @registry = registry
    @logger   = logger
  end

  attr_reader :registry

  def foreground_job
    @record.foreground_job
  end

  def write_system_files(session_h, dedupe: false)
    @record.write_system_files(@locator, session_h, dedupe:)
  end

  # Every job with a saved conversation dir: its own chain half, kind, status and
  # shown tail. The saved system id is passed in: this object is built before the
  # CLI has resolved one, and a resume reads the jobs of the session it resumed.
  def job_restores
    @locator.job_restores
  end

  # The saved shown tail of a job (its own replay.json), for the foreground
  # buffer a resumed run redraws. [] when the job has no replay.json.
  def replay_tail_of(job_id)
    tail_path = @locator.job_replay_file_path(job_id)
    return [] unless File.file?(tail_path)

    JSON.parse(File.read(tail_path), symbolize_names: true)
  end

  # Saved job ids with no live Job under them: dropped by the retention rule, or
  # not rebuilt by this resume. The edges naming them stay dangling.
  def dropped_job_ids
    job_restores.map { |restore| restore[:id] }.reject do |job_id|
      @registry.job(job_id)
    end
  end

  # Remove ONE job from a saved system: unlink the index entry before rm_rf so
  # a crash between the two leaves a recoverable orphan dir, never a dangling
  # id a resume tries to rebuild ("The drop rule", doc/session_layers_design.md).
  #
  # The write-back is atomic like every other record write (#886). It is still a
  # read-modify-write: two saves racing here can lose an index entry, which
  # per-file atomicity does not promise to prevent.
  def remove_job(job_id)
    path = @locator.system_file_path
    if File.file?(path)
      system = JSON.parse(File.read(path), symbolize_names: true)
      system[:jobs] = Array(system[:jobs]).reject do |entry|
        (entry[:id] || entry["id"]) == job_id
      end
      AtomicWrite.write(path, JSON.generate(system), logger:)
    end

    FileUtils.rm_rf(@locator.job_dir(job_id))
    registry.remove_job(registry.job(job_id))
    job_id
  end

  # The system half is written on every call, even when no job chain is
  # non-empty: the caller has already decided the run is worth saving (a
  # settings-only change has an empty chain but must still persist).
  def save_run
    # A save is the SYSTEM's write: system.json plus every retained job's own
    # files, in ONE call by the run's owner. A SessionManager never assembles
    # this - system.json carries the SYSTEM's access list and digest cache, and
    # each job TurnEngine has its own SessionFileCache.
    #
    # Every job with an agent is written, whatever its status: a job that ran a
    # turn and was never :done is still :pending, so gating on finished? left
    # background chains unwritten and the resume with nothing to rebuild (#548).
    # Marking such a job :finished so it would save is the wrong fix - Job#finish
    # delivers its result to a live requester. A job with an empty chain is still
    # written: its job.json and model state have to survive, and whether the run
    # is worth saving at all is JobRegistry#any_job_has_session_state?'s question.
    #
    # THREADING: a job whose worker has a ROUND RUNNING is never read or written
    # here - main posts a :save ask and that job's own worker writes its own
    # chain on its own thread. A worker parked with no round mutates nothing, so
    # main may write that job itself. Reading a chain a round is mutating is the
    # violation this rule prevents; the exit save reaches it after MainLoop has
    # stopped the workers.
    @registry.jobs.each do |job|
      turn_engine = job.turn_engine
      next if turn_engine.nil?

      next if ask_busy_worker?(job)

      turn_engine.session_manager.job_id = job.id
      # A job whose files are already on disk writes nothing (#766), and its
      # line follows the write - the system line below still names every job.
      log_job_save(job, "run save") if turn_engine.session_manager.save_job_session
    end

    # The system half describes the system through its foreground job: the
    # foreground carries the run's own FileList, so its to_h is where the system's
    # access list, digest cache and workdir come from.
    turn_engine = @registry.foreground_job&.turn_engine
    return @locator.session_id if turn_engine.nil?

    # chain: false - system.json carries no conversation, and reading the chain of
    # a job whose worker is live is what the threading rule forbids (issue #725).
    write_system_files(turn_engine.session.to_h(turn_engine.file_list, chain: false))
    saved_file = File.basename(@locator.system_file_path)

    logger.info "system saved: #{@registry.jobs.size} job(s) (#{saved_file})"

    # Must run after the index is written: it is the enumeration of what survives.
    prune_stale_job_dirs
    @locator.session_id
  end

  # The system half ALONE, for the run's save heartbeat (issue #725): system.json
  # plus every retained job's job.json and replay.json, refreshed while the run is
  # alive. Until now this half was written only at exit (or by /save), so a fatal
  # crash lost it: a job started after the last save was on disk as a chain dir
  # the stale index never named, invisible to a resume and deleted by the next
  # run's prune_stale_job_dirs.
  # No chain is read: the chain halves belong to their jobs' own writers, so this
  # stays main-safe beside live workers. It never prunes - a live job is always in
  # the index it just wrote, and pruning mid-run could only remove what a
  # retention rule has already dropped. A beat whose system record is byte-identical
  # to the last one writes nothing. Answers the session id when it wrote, nil when
  # there is no foreground engine or nothing changed.
  def save_system_half
    turn_engine = @registry.foreground_job&.turn_engine
    return nil if turn_engine.nil?

    session_h = turn_engine.session.to_h(turn_engine.file_list, chain: false)
    write_system_files(session_h, dedupe: true) ? @locator.session_id : nil
  end

  # Prune saved job dirs the freshly-written index no longer names (#557).
  # Enumerate dirs from DISK, not the index: a resumed job rebuilt from disk
  # stays in @jobs, so its dir is in that index and is never a candidate.
  def prune_stale_job_dirs
    return unless @locator.system_dir?

    index = Array(@locator.read_system[:jobs]).filter_map do |entry|
      entry[:id] || entry["id"]
    end
    jobs_dir = File.join(@locator.session_dir, SessionLocator::JOBS_DIR)
    return unless File.directory?(jobs_dir)

    Dir.glob(File.join(jobs_dir, "*")).each do |path|
      next unless File.directory?(path)

      FileUtils.rm_rf(path) unless index.include?(File.basename(path).to_i)
    end
  end

  # A worker with a round RUNNING is mutating its job's chain: main posts the
  # ask and that worker writes its own session on its own thread. A parked
  # worker is not mutating anything, so main writes that job itself.
  def ask_busy_worker?(job)
    return false unless job.worker&.turn_live?

    job.request_save
    log_job_save(job, "save requested")
    true
  end

  private

  def log_job_save(job, tag)
    logger.info("job #{job.id} saved (#{tag})")
  end
end
