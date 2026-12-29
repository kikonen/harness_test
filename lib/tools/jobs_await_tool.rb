# frozen_string_literal: true

require_relative "../tool"

module Tools
  # jobs.await (issue #773): the in-turn rung of the wait ladder. Sleep is for
  # TIME (no event to wait for), yield is for FREE waits (end the turn - a job's
  # answer or finish wakes an idle worker), await is for an EVENT this turn
  # needs now. It blocks the calling worker on its own job's queue - the tool
  # runs on the worker thread, so it admits arrivals itself under a bounded
  # deadline (Job#await_deliveries) - and CLAIMS the deliveries it waited for:
  # consumed, returned as this tool's result, never read twice at the turn's
  # request boundary. job_id is one id or a SET: a set takes the FIRST
  # delivery among them (all: false) or waits for EVERY job (all: true).
  # A job that can never deliver - gone from the run, or finished with its
  # answer already claimed - is named as such instead of waited for to the
  # deadline. Design: doc/await_tool_design.md
  class JobsAwaitTool < Tool
    # The same "low minutes" cap as time.sleep: a wrong value stays a wait,
    # not a stall. An over-cap request is clamped, and the return says so.
    MAX_WAIT_SECONDS = 300
    DEFAULT_WAIT_SECONDS = 120

    # One message for every malformed job_id: the schema takes an integer or a
    # list of them, and the error says exactly that.
    BAD_IDS = "error: job_id must be a non-negative integer or a list of them"

    def initialize(turn_engine, logger:)
      @turn_engine = turn_engine
      super(
        name: "jobs.await",
        description: "Blocks the calling worker until the named job delivers " \
          "something - an answer to your ask, or its finish - or the wait " \
          "passes, then returns what it delivered. job_id takes one id or a " \
          "LIST of them: with a list, all: false (the default) returns the " \
          "FIRST delivery among the set - the others stay staged - and " \
          "all: true waits until EVERY job has delivered. Use it when THIS " \
          "turn needs that result to continue. Otherwise end the turn " \
          "instead: a job's answer or finish wakes an idle worker by itself, " \
          "the free wait. A timeout is honest, not fatal - a late delivery " \
          "still arrives as a peer message. The wait unwinds if the turn is " \
          "aborted.",
        parameters: {
          type: "object",
          properties: {
            job_id: {
              anyOf: [
                {
                  type: "integer",
                  description: "The id of the job to wait for " \
                    "(from agent.spawn / agent.list)"
                },
                {
                  type: "array",
                  items: { type: "integer" },
                  description: "A set of job ids to wait for together"
                }
              ],
              description: "One job id, or a list of them"
            },
            all: {
              type: "boolean",
              description: "With a set: true waits for EVERY job to deliver, " \
                "false (the default) returns the first delivery among them"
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
      ids, invalid = parse_ids(args["job_id"])
      return invalid if invalid

      all = args.fetch("all", false)
      return "error: all must be true or false" unless [true, false].include?(all)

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

      registry = @turn_engine.registry
      return "error: no registry - this run has no jobs" if registry.nil?

      job = registry.job(@turn_engine.session_manager.job_id)
      return "error: no job runs this call" if job.nil?
      return "error: a job cannot await itself" if ids.include?(job.id)

      # A delivery already held IS a result: it validates its id before any
      # lookup, so a job that finished and was dropped still answers here.
      held = job.peek_deliveries_from(ids)
      ids.each do |id|
        next if held.key?(id)

        target = registry.job(id)
        return "error: job ##{id} is not known to this run" if target.nil?
        return not_yours(id, target) unless target.requester_id == job.id
      end

      will_wait = all ? held.size < ids.size : held.empty?
      announce(ids, wait) if will_wait

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result   = job.await_deliveries(ids, all:, timeout: wait)
      found    = result[:deliveries]
      gone     = result[:gone]
      finished = result[:finished]
      elapsed  = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      waited   = will_wait ? elapsed.round(1) : 0
      cap      = capped && will_wait ? cap_text(raw_timeout) : nil

      shape(ids, found, gone, finished, all, wait, waited, cap)
    end

    private

    # job_id is one id or a set: parse it into a validated, de-duplicated list.
    # Returns [ids, nil], or [nil, error line].
    def parse_ids(raw)
      return [nil, BAD_IDS] unless raw.is_a?(Integer) || raw.is_a?(Array)

      ids = (raw.is_a?(Integer) ? [raw] : raw).uniq
      return [nil, BAD_IDS] unless ids.all? { |id| id.is_a?(Integer) && id >= 0 }
      return [nil, "error: job_id must name at least one job"] if ids.empty?

      [ids, nil]
    end

    # The shape of the return. One id - or a set taking its FIRST delivery -
    # answers with the winner line; a set that waits for EVERY job lists every
    # delivery, or names the job that stayed silent and keeps what arrived. A
    # job that can never deliver is named as such - it will never answer.
    def shape(ids, found, gone, finished, all, wait, waited, cap)
      return shape_all(ids, found, gone, finished, wait, cap) if all && ids.size > 1

      if found.empty?
        line = empty_line(ids, gone, finished, wait)
        return "#{line}#{cap_tail(cap)}"
      end

      job_id, event = found.first
      "#{delivered_line(job_id, event, waited)}#{cap_tail(cap)}"
    end

    # Nothing delivered: say WHY. A dead job - gone from the run, or finished
    # with its answer already claimed - can never answer; a job that is merely
    # silent might yet (a late delivery arrives as a peer message).
    def empty_line(ids, gone, finished, wait)
      if gone.any? || finished.any?
        return dead_set_line(ids, gone, finished) if ids.size > 1

        return dead_line(ids.first, finished)
      end

      ids.size == 1 ? timeout_line(ids.first, wait) : none_line(ids, wait)
    end

    # The every-job shape: the complete set lists each delivery; the partial
    # one names the job that stayed silent. The deliveries that DID arrive are
    # claimed either way - listed here, never read a second time.
    def shape_all(ids, found, gone, finished, wait, cap)
      missing = ids.find { |id| !found.key?(id) }
      items   = ids.filter_map { |id| delivery_item(id, found[id]) if found.key?(id) }
      body    = items.empty? ? "" : "\n#{items.join("\n")}"
      return "all #{ids.size} jobs delivered:#{body}#{cap_tail(cap)}" if missing.nil?

      dead = ids.find { |id| gone.include?(id) || finished.include?(id) }
      head = if dead.nil?
               "error: job ##{missing} did not deliver within #{wait}s " \
                 "(#{items.size} of #{ids.size} delivered):"
             elsif gone.include?(dead)
               "error: job ##{dead} is gone from the run " \
                 "(#{items.size} of #{ids.size} delivered):"
             else
               "error: job ##{dead} already finished and delivered " \
                 "(#{items.size} of #{ids.size} delivered):"
             end
      "#{head}#{body}\na late delivery still arrives as a peer message" + cap_tail(cap)
    end

    # The result line: what the job delivered, and how long the wait took when
    # it took any. A finished job may deliver no value at all - said so, not
    # hidden behind an empty string.
    def delivered_line(job_id, event, waited)
      return "job ##{job_id} delivered: #{payload_text(event)}" unless waited.positive?

      "job ##{job_id} delivered after #{waited}s: #{payload_text(event)}"
    end

    def delivery_item(job_id, event)
      "##{job_id}: #{payload_text(event)}"
    end

    def payload_text(event)
      event.payload.nil? ? "(no value)" : event.payload.to_s
    end

    def timeout_line(job_id, wait)
      "error: job ##{job_id} did not deliver within #{wait}s - a late " \
        "delivery still arrives as a peer message"
    end

    # A dead job, said per id: gone from the run, or finished with its answer
    # already claimed (a finished job whose delivery is still staged is
    # claimed at once, never named here).
    def dead_line(job_id, finished)
      if finished.include?(job_id)
        "error: job ##{job_id} already finished and delivered - nothing is " \
          "left to wait for"
      else
        "error: job ##{job_id} is gone from the run - a late delivery still " \
          "arrives as a peer message"
      end
    end

    def dead_set_line(ids, gone, finished)
      reason = if gone.any? && finished.any?
                 "the jobs are gone from the run or already finished - " \
                   "nothing is left to wait for"
               elsif finished.any?
                 "the jobs already finished and delivered - nothing is left " \
                   "to wait for"
               else
                 "the jobs are gone from the run - a late delivery still " \
                   "arrives as a peer message"
               end
      "error: none of jobs #{id_list(ids)} delivered: #{reason}"
    end

    def none_line(ids, wait)
      "error: none of jobs #{id_list(ids)} delivered within #{wait}s - a late " \
        "delivery still arrives as a peer message"
    end

    def id_list(ids)
      ids.map { |id| "##{id}" }.join(", ")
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
    def announce(ids, wait)
      label = ids.size == 1 ? "job ##{ids.first}" : "jobs #{id_list(ids)}"
      Worker.emit(
        :spinner_detail,
        origin: name,
        content: { message: "awaiting #{label} (up to #{wait}s)" })
    end

    def cap_text(requested)
      "(requested #{requested}s, capped at #{MAX_WAIT_SECONDS}s)"
    end

    def cap_tail(cap)
      cap ? " #{cap}" : ""
    end
  end
end
