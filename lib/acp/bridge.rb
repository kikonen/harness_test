# frozen_string_literal: true

module Acp
  # The harness-side adapter between the protocol layer and the run. Each ACP
  # session gets its OWN harness job (a :main job with the :spawn lifecycle
  # row, so a round's :done never closes it and the same job serves the
  # session's next prompt), and a prompt turn is that job's :submit round.
  #
  # ACP mode runs WITHOUT the MainLoop, so the bridge owns the registry inbox
  # while a turn is live: it ticks the registry (full record semantics, so a
  # sub-agent's answer still routes to its requester), watches its own job's
  # :done, and answers any consent/dialog request as a decline - a worker
  # blocked on a request would otherwise hang the turn forever. The real
  # mapping (ACP elicitation, client fs/terminal) is a later increment.
  #
  # Turns are serialized: one prompt at a time across all sessions. The
  # registry inbox is ONE queue, and only one drain may serve it.
  class Bridge
    def initialize(registry:, harness_factory:, file_list:, logger: nil)
      @registry = registry
      @factory  = harness_factory
      @file_list = file_list
      @logger = logger
      @turn_lock     = Mutex.new
      @sessions_lock = Mutex.new
      @sessions  = {}
      @cancelled = {}
    end

    def prompt(session_id:, cwd:, blocks:, mcp_servers: nil, &emit)
      text = blocks.filter_map { |b| b["text"] if b["type"] == "text" }.join("\n")
      @turn_lock.synchronize do
        job = session_for(session_id, cwd, mcp_servers)[:job]
        @registry.record_user_prompt(text, job:)
        @registry.route_input(job.id, text)
        wait_turn(session_id, job, emit)
      end
    end

    # Never takes the turn lock: the cancel arrives WHILE the turn it cancels
    # holds it, and the abort must reach the worker immediately.
    def cancel(session_id)
      job = nil
      @sessions_lock.synchronize do
        @cancelled[session_id] = true
        job = @sessions.dig(session_id, :job)
      end
      job&.worker&.abort
    end

    private

    def session_for(session_id, cwd, mcp_servers)
      @sessions_lock.synchronize do
        @cancelled[session_id] = false
        @sessions[session_id] ||= create_session(session_id, cwd, mcp_servers)
      end
    end

    def create_session(session_id, cwd, mcp_servers)
      # The cwd ACP names is honored only when it IS the run's working
      # directory: a second FileList would need its own grants and protected
      # dirs, and running an ungranted tree from a wire-supplied path is not
      # a trade this increment makes. Warn and run in the process's workdir.
      if cwd != @file_list.workdir
        @logger&.warn(
          "acp: session #{session_id} cwd #{cwd} differs from the run's " \
            "workdir #{@file_list.workdir}; running in the latter")
      end
      register_mcp_servers(session_id, mcp_servers)

      job = @factory.add_harness_job(
        kind: :main, launch: :spawn, base_file_list: @file_list)
      @logger&.info("acp: session #{session_id} -> job ##{job.id}")
      { job:, cwd: }
    end

    # The client's servers join the run's declared set BEFORE the job is
    # built: the registry reads the declared list at build time, and the
    # shared Mcp manager connects them (and caches by name) from then on.
    def register_mcp_servers(session_id, servers)
      return if servers.nil? || servers.empty?

      accepted = @factory.register_mcp_servers(servers)
      names = accepted.map { |s| s[:name] }.join(", ")
      suffix = names.empty? ? "" : " (#{names})"
      @logger&.info(
        "acp: session #{session_id} declares " \
          "#{accepted.size} MCP server(s)#{suffix}")
    end

    def wait_turn(session_id, job, emit)
      loop do
        event = @registry.tick
        next if event.nil? || event[:job] != job.id

        case event[:type]
        when :__request__
          decline_request(job, event)
        when :done
          return finish(session_id, job, event[:result], emit)
        end
      end
    end

    def decline_request(job, event)
      @logger&.warn(
        "acp: job ##{job.id} request #{event[:kind]} has no dialog surface " \
          "in ACP mode; declining")
      job.worker&.respond(nil) if job.awaiting?
    end

    def finish(session_id, job, result, emit)
      stop = @cancelled[session_id] ? "cancelled" : "end_turn"
      text = result.to_s
      unless text.empty?
        emit.call(
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: })
      end
      @logger&.info("acp: job ##{job.id} turn done (#{stop})")
      stop
    end
  end
end
