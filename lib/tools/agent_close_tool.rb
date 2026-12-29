# frozen_string_literal: true

require_relative "../tool"

module Tools
  # agent.close - close a conversable peer THIS job started (issue #286 Step B,
  # Increment 5). A :spawn peer stays open for another message (explicit-close-only
  # lifetime), so SOMETHING must end it: this is that verb. It posts a :close event
  # on the registry's single inbox; the MAIN drain handles it (JobRegistry#record)
  # by finishing the job and STOPPING its worker, because finish (retain) mutates
  # @jobs and stopping another thread is main-only. The worker ends at once (a later
  # send cannot re-open the closed peer), but the engine stays attached until trim,
  # so the closed peer keeps readable stats in the roster's history. (issue #618)
  #
  # Parent-only, the counterpart to agent.list/agent.send: only the job that
  # started the peer may close it, so an agent cannot tear down a sibling or
  # another parent's child.
  class AgentCloseTool < Tool
    def initialize(turn_engine, logger:)
      @turn_engine = turn_engine
      super(
        name: "agent.close",
        description: "Closes a sub-agent peer you started (agent.spawn) and opened " \
          "for follow-ups. It stops answering, releases its worker, and you can no " \
          "longer send to it. You can only close your own peers.",
        parameters: {
          type: "object",
          properties: {
            to: {
              type: "integer",
              description: "The peer job id to close (from agent.spawn / agent.list)"
            }
          },
          required: %w[to],
        },
        logger:)
    end

    def execute(args)
      registry = @turn_engine.registry
      return "error: no registry - this run cannot close a job" if registry.nil?

      me = registry.job(@turn_engine.session_manager.job_id)
      return "error: no job runs this call" if me.nil?

      id = args["to"].to_s.delete("#").strip.to_i
      target = registry.job(id)
      return "error: no job ##{id} is retained" if target.nil?
      unless target.requester_id == me.id
        return "error: job ##{id} is not your peer - close only jobs you started"
      end

      # Do not finish here: execute runs on THIS job's worker thread, and finishing
      # (retain) + stopping the peer's worker are main-thread-only. Post a :close
      # control event onto the shared inbox; the drain applies it on main.
      target.push_event(type: :close)
      status(:info, "closing job ##{id}")
      "closing job ##{id} - it stops answering and its worker is released"
    end
  end
end
