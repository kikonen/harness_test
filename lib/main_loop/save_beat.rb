# frozen_string_literal: true

require_relative "../error_text"

# The run's save heartbeat (#588): every interval the beat posts a :save ask
# onto every LIVE job's queue and refreshes the SYSTEM half (system.json,
# each job.json, replay.json) that no job can persist for itself (#725). One
# instance per MainLoop, built by MainLoop#initialize; the loop's tick calls
# +beat+. Design: doc/unified_loop_design.md.
class MainLoop
  # The main thread only POSTS - each job's own worker performs the write on
  # its own thread when it takes the :save event (an idle worker takes it on
  # its next tick, a live one at its next safe point). Only a job with a
  # HARNESS (a chain of its own) AND A LIVE WORKER (a reader that will take
  # the event) AND NOT ALREADY FINISHED is asked. A restored or stopped job
  # has no reader, so an ask to it would sit in its queue forever and grow
  # it. A FINISHED one-off is skipped too: it keeps a parked-but-alive worker
  # until the retention trim retires it, but its chain is static, so re-saving
  # it every beat is churn that never changes the file - the exit save
  # (SystemSaver#save_run) writes it whatever its status, and it reopens to
  # :running (resuming the beat) only when a new round claims it. The ask is
  # never gated on auto_save (the worker-side gates decide whether a write
  # runs).
  class SaveBeat
    SAVE_HEARTBEAT_INTERVAL = 60.0

    def initialize(registry:, system_saver:, settings:, logger:)
      @registry       = registry
      @system_saver   = system_saver
      @settings       = settings
      @logger         = logger
      @next_save_beat =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) + SAVE_HEARTBEAT_INTERVAL
    end

    def beat
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if now < @next_save_beat

      @next_save_beat = now + SAVE_HEARTBEAT_INTERVAL
      @registry.jobs.each do |job|
        next if job.finished? || job.turn_engine.nil? || !job.worker&.alive?

        job.request_save
        # debug, not info: the beat is periodic, and an info line per job per
        # interval is the noise issue #766 is about.
        @logger.debug("job #{job.id} save requested (heartbeat)")
      end
      write_system_half
    end

    private

    # The beat's other half (issue #725): the system record - the jobs index,
    # each job's own record and its replay tail. A job's writer can only
    # persist that job's chain, so before this the system half existed only
    # in the exit save (or an explicit /save): a fatal crash lost every job
    # started since the last one, and the next run's prune then deleted those
    # chain dirs. It is main's write and it reads no chain, so it is safe
    # beside live workers.
    def write_system_half
      # --no-auto-save (or 'auto_save: false') means no periodic writing,
      # this included; /save and the exit save stay the explicit ones.
      return unless @settings.auto_save_enabled?

      @logger.info("system half saved (heartbeat)") if @system_saver.save_system_half
    rescue StandardError => e
      # A failed beat is not fatal to the run: the chain halves went out on
      # their own asks, and the next beat retries.
      @logger.error ErrorText.detailed(e, "heartbeat system save failed")
    end
  end
end
