# frozen_string_literal: true

require_relative "../tool"

module Tools
  # jobs.await (issue #773): the in-turn rung of the wait ladder. Sleep is for
  # TIME (no event to wait for), yield is for FREE waits (end the turn - a job's
  # answer or finish wakes an idle worker), await is for an EVENT this turn
  # needs now. It blocks the calling worker on its own job's queue - the tool
  # runs on the worker thread, so it admits arrivals itself under a bounded
  # deadline (Job#await_delivery) - and CLAIMS the delivery it waited for:
  # consumed, returned as this tool's result, never read twice at the turn's
  # request boundary. Design: doc/await_tool_design.md
  class JobsAwaitTool < Tool
    # The same "low minutes" cap as time.sleep: a wrong value stays a wait,
    # not a stall. An over-cap request is clamped, and the return says so.
    MAX_WAIT_SECONDS = 300
    DEFAULT_WAIT_SECONDS = 120

    def initialize(harness, logger:)
      @harness = harness
      super(
        name: "jobs.await",
        description: "Blocks the calling worker until the named job delivers " \
          "something - an answer to your ask, or its finish - or the wait " \
          "passes, then returns what it delivered. Use it when THIS turn " \
          "needs that result to continue. Otherwise end the turn instead: a " \
          "job's answer or finish wakes an idle worker by itself, the free " \
          "wait. A timeout is honest, not fatal - a late delivery still " \
          "arrives as a peer message. The wait unwinds if the turn is " \
          "aborted.",
        parameters: {
          type: "object",
          properties: {
            job_id: {
              type: "integer",
              description: "The id of the job to wait for (the number " \
                "agent.spawn returned, or a /jobs id)"
            },
            timeout: {
              type: "number",
              description: "Seconds to wait (default #{DEFAULT_WAIT_SECONDS}, " \
                "capped at #{MAX_WAIT_SECONDS})"
            }
          },
          required: ["job_id"]
        },
        logger:)
    end

    def execute(args)
      job_id = args["job_id"]
      unless job_id.is_a?(Integer) && job_id >= 0
        return "error: job_id must be a non-negative integer"
      end

      raw_timeout = args["timeout"]
      if raw_timeout.nil?
        wait = DEFAULT_WAIT_SECONDS
      elsif raw_timeout.is_a?(Numeric) && raw_timeout.positive?
        wait = raw_timeout
      else
        return "error: timeout must be a positive number"
      end
      capped = wait > MAX_WAIT_SECONDS
      wait   = MAX_WAIT_SECONDS if capped

      registry = @harness.registry
      return "error: no registry - this run has no jobs" if registry.nil?

      job = registry.job(@harness.session_manager.job_id)
      return "error: no job runs this call" if job.nil?
      return "error: a job cannot await itself" if job_id == job.id

      # A delivery already held IS the result: claim it before any lookup, so a
      # job that finished and was dropped still answers here.
      event = job.claim_delivery(job_id)
      return delivered_line(job_id, event.payload, 0) unless event.nil?

      target = registry.job(job_id)
      return "error: job ##{job_id} is not known to this run" if target.nil?
      return not_yours(job_id, target) unless target.requester_id == job.id

      announce(job_id, wait)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      event   = job.await_delivery(job_id, wait)
      if event.nil?
        return timeout_line(job_id, wait, capped, raw_timeout)
      end

      waited = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(1)
      line = delivered_line(job_id, event.payload, waited)
      return line unless capped

      "#{line} (requested #{raw_timeout}s, capped at #{MAX_WAIT_SECONDS}s)"
    end

    private

    # The result line: what the job delivered, and how long the wait took when
    # it took any. A finished job may deliver no value at all - said so, not
    # hidden behind an empty string.
    def delivered_line(job_id, payload, waited)
      value = payload.nil? ? "(no value)" : payload.to_s
      return "job ##{job_id} delivered: #{value}" unless waited.positive?

      "job ##{job_id} delivered after #{waited}s: #{value}"
    end

    def timeout_line(job_id, wait, capped, requested)
      line = "error: job ##{job_id} did not deliver within #{wait}s - a late " \
        "delivery still arrives as a peer message"
      return line unless capped

      "#{line} (requested #{requested}s, capped at #{MAX_WAIT_SECONDS}s)"
    end

    # A job delivers to ITS requester: awaiting someone else's job would wait
    # for a delivery that lands in another inbox - said up front, not learned
    # through a timeout.
    def not_yours(job_id, target)
      if target.requester_id.nil?
        "error: job ##{job_id} has no requester - its delivery reaches nobody"
      else
        "error: job ##{job_id} delivers to job ##{target.requester_id}, not to you"
      end
    end

    # The wait on the status head - the one universal channel (#747): the
    # runner's announce already names the tool, this names the wait.
    def announce(job_id, wait)
      Worker.emit(
        :spinner_detail,
        origin: name,
        content: { message: "awaiting job ##{job_id} (up to #{wait}s)" })
    end
  end
end
