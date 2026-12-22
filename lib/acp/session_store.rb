# frozen_string_literal: true

require "json"
require "fileutils"

require_relative "../session_locator"

module Acp
  # The one piece of ACP state that has to outlive the process: which harness
  # run and job a client's sessionId belongs to. The bridge mints the id and
  # builds the job, and a client that restarts the agent arrives in a NEW
  # process carrying the id and nothing else - so the mapping goes to disk the
  # moment the job exists, before its first turn, and a kill mid-turn still
  # leaves it behind.
  #
  #   .harness/sessions/<run id>/acp.json   {"<acp sessionId>": {"job_id": 0}}
  #
  # One file per RUN, beside the session it describes, so removing a session
  # removes its mapping with it. Several runs may name the same id - every
  # restart maps it again into a fresh run's dir - and the newest is the live one.
  class SessionStore
    MAP_FILE = "acp.json"

    def initialize(locator:, logger:)
      @locator = locator
      @logger  = logger
    end

    # +acp_session_id+ is served by +job_id+ of this run. A write that fails is
    # a warning, never a failed session: the run keeps serving, and only the NEXT
    # restart loses the way back.
    def remember(acp_session_id, job_id)
      path = map_path
      map  = read_json(path)
      map[acp_session_id] = { "job_id" => job_id }
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.generate(map))
      @logger.info("acp: session #{acp_session_id} mapped to job ##{job_id}")
      job_id
    rescue SystemCallError => e
      @logger.warn("acp: could not write #{MAP_FILE}: #{e.class}: #{e.message}")
      nil
    end

    # {session_id:, job_id:} of the saved run an id maps to, or nil. Newest wins:
    # a restart maps the same id into a new run's dir, so the last write is the
    # conversation that is live now.
    def find(acp_session_id)
      return nil if acp_session_id.to_s.empty?

      candidates(acp_session_id).max_by { |hit| File.mtime(hit[:path]) }
    end

    # The resume data of one job of a saved run: that run's system half merged
    # with the job's own record, the shape a --resume hands a job. nil when the
    # run holds nothing to restore - its job dir is gone, or it never saved one.
    def resume_data_for(session_id, job_id)
      saved   = SessionLocator.new(@locator.workdir, session_id:)
      restore = saved.job_restore_hash(job_id)
      return restore unless restore.empty?

      # A flat session keeps its one conversation in the session file itself.
      flat = system_record(saved)
      flat.key?(:messages) ? flat : nil
    end

    private

    def candidates(acp_session_id)
      Dir.glob(File.join(@locator.sessions_dir, "*", MAP_FILE)).filter_map do |path|
        entry = read_json(path)[acp_session_id]
        next if entry.nil?

        {
          path:,
          session_id: File.basename(File.dirname(path)),
          job_id: entry["job_id"]
        }
      end
    end

    # The system half when the run wrote one. An ACP run writes each job's own
    # files as its turns end and the system half only on the way out, so a killed
    # run usually has the chain and no index - and the job's own record still
    # reads. Whatever the half does not give is not worth failing a load over.
    def system_record(saved)
      saved.read_session
    rescue StandardError => e
      @logger.info("acp: no usable system half (#{e.class}: #{e.message})")
      {}
    end

    def map_path
      File.join(@locator.session_dir, MAP_FILE)
    end

    def read_json(path)
      return {} unless File.file?(path)

      JSON.parse(File.read(path))
    rescue JSON::ParserError
      {}
    end
  end
end
