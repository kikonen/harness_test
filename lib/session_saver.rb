# frozen_string_literal: true

require "json"
require "fileutils"

require_relative "atomic_write"
require_relative "error_text"
require_relative "worker"

# WHERE and WHEN a job's own chain reaches disk (#588): the two job files
# (#650 - messages.json + session.json), the interval gates that de-dup the
# boundary saves, and the per-job lock that serializes this writer with the
# run owner's (#822). One per SessionManager, built by its #initialize; the
# manager's save verbs delegate here. A save writes ONLY this job's own files -
# the system half is the run owner's record (SystemSaver).
class SessionSaver
  # De-dups the pre-send and post-turn saves when the round trip is fast.
  AUTOSAVE_MIN_INTERVAL = 0.5

  # How often a live tool loop saves its own chain. A loop can run for an hour
  # without ever hitting pre-send or post-turn, so without this the whole
  # loop's work is unsaved until it ends.
  SAVE_DURING_LOOP_INTERVAL = 60.0

  # A save writes this job's OWN jobs/<id>/session.json, never the
  # foreground's. The run's owner sets it; the main turn is job 0 (the
  # default).
  attr_accessor :job_id

  # +param_overrides+ is a zero-arg callable: the SessionManager builds its
  # shared ParamOverrides lazily and the /param and /model commands share it,
  # so the saver resolves the instance at save time instead of holding it.
  def initialize(session:, file_list:, locator:, settings:, model_config:,
                 param_overrides:, logger:)
    @session         = session
    @file_list       = file_list
    @locator         = locator
    @settings        = settings
    @model_config    = model_config
    @param_overrides = param_overrides
    @logger          = logger
    @job_id          = 0
    @last_autosave   = 0
    @save_lock       = Mutex.new
  end

  # A job's save writes only its OWN chain: the system half belongs to the run
  # owner, written by its SystemSaver over the registry. The interval only
  # de-dups saves that repeat the same state; a caller that says NOW means it
  # (a compaction, which rewrites the whole chain) always writes.
  def maybe_auto_save(tag, force: false)
    return unless @settings.auto_save_enabled?
    return if @session.empty?

    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return if !force && now - @last_autosave < AUTOSAVE_MIN_INTERVAL

    @last_autosave = now
    begin
      save_job_session
      @logger.info "auto-save (#{tag})"
    rescue StandardError => e
      Worker.emit(
        :warn,
        origin: :session_manager,
        content: "auto-save failed: #{ErrorText.label(e)}")
    end
  end

  # A tool loop can run for an hour without reaching pre-send or post-turn, so
  # the chain would sit unsaved for the whole loop. Called at each
  # iteration's safe point: it writes only when SAVE_DURING_LOOP_INTERVAL has
  # passed, so a long loop gets a steady cadence and a short one costs nothing
  # extra.
  def maybe_save_during_loop
    return unless @settings.auto_save_enabled?
    return if @session.empty?

    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return if now - @last_autosave < SAVE_DURING_LOOP_INTERVAL

    @last_autosave = now
    begin
      save_job_session
      @logger.info "auto-save (tool loop)"
    rescue StandardError => e
      Worker.emit(
        :warn,
        origin: :session_manager,
        content: "auto-save failed: #{ErrorText.label(e)}")
    end
  end

  # Saves only this job's own conversation file. system.json and the per-job
  # job.json/replay.json are the run owner's (SystemSaver#save_run): a
  # per-job writer would overwrite the foreground's grants and digests with
  # its own. Returns whether ANY file was written - a save whose files are
  # already on disk writes nothing (issue #766), and the callers log only a
  # real save.
  #
  # issue #822: the run owner (save_run, the finish save, exit, /save) AND
  # this job's own worker (:save ask, auto-save) write these two files, and
  # the turn_live? guard between them is a sample, not a claim - so the read
  # AND the write are ONE critical section: the writers can neither tear a
  # file nor land a stale snapshot after a newer one.
  def save_job_session
    @save_lock.synchronize do
      session_h = @session.to_h(@file_list)

      write_own_job_session(session_h)
    end
  end

  private

  # Two files, one save (#650): the chain in messages.json, the metadata in
  # session.json. The chain is written FIRST - a save interrupted between the
  # two leaves the newer chain on disk with metadata no older than it, which
  # is the recoverable direction; the reverse would resume a stale chain.
  def write_own_job_session(session_h)
    FileUtils.mkdir_p(@locator.job_dir(job_id))
    wrote_chain = write_json_if_changed(
      @locator.job_messages_file_path(job_id),
      Array(session_h[:messages]))
    wrote_meta = write_json_if_changed(
      @locator.job_session_file_path(job_id),
      job_session_json(session_h))

    wrote_chain || wrote_meta
  end

  # Each file is compared with what is ALREADY on disk and only a difference
  # is written: the heartbeat asks every interval, and a job whose chain did
  # not change would otherwise be rewritten with identical bytes every time
  # (issue #766). Comparing with DISK (not an in-memory digest) also repairs
  # a file deleted or edited behind the run's back. The return value says
  # whether THIS file was written, so the callers can log a save only when
  # one happened. The comparison is BYTE-wise (.b): binread is ASCII-8BIT,
  # and == against a UTF-8 string is false for non-ASCII content even when
  # the bytes match.
  def write_json_if_changed(path, data)
    payload = JSON.generate(data)
    return false if File.file?(path) && File.binread(path) == payload.b

    AtomicWrite.write(path, payload, logger: @logger)
    true
  end

  # Carries NO session_id: a job is named by its directory plus the id
  # system.json records (doc/session_layers_design.md), so the run UUID is
  # never duplicated in a job file. version/created_at are read
  # unconditionally by Session#restore, so a job restored from its own file
  # must supply them. The message chain is NOT here since #650: it lives in
  # the job's own messages.json, written beside this file, because it is
  # ~82% of the bytes and buries the metadata a human goes looking for.
  def job_session_json(session_h)
    {
      version: session_h[:version],
      created_at: session_h[:created_at],
      user_prompts: session_h[:user_prompts],
      last_stats: session_h[:last_stats],
      active_profile_id: @model_config.active_profile_id,
      param_overrides: @param_overrides.call.to_h
    }
  end
end
