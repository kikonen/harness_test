# frozen_string_literal: true

require_relative "../tool"

module Tools
  # agent.close - close a conversable peer THIS job started (issue #286 Step B,
  # Increment 5). A :spawn peer stays open for another message (explicit-close-only
  # lifetime), so SOMETHING must end it: this is that verb. It calls Job#finish,
  # which closes the job (so it leaves the open set and becomes a retention trim
  # candidate, releasing its worker thread when trimmed) and hands the requester
  # the close as a nil delivery - the peer answering no more.
  #
  # Parent-only, the counterpart to agent.list/agent.send: only the job that
  # started the peer may close it, so an agent cannot tear down a sibling or
  # another parent's child.
  class AgentCloseTool < Tool
    def initialize(harness, logger:)
      @harness = harness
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
      registry = @harness.registry
      return "error: no registry - this run cannot close a job" if registry.nil?

      me = registry.job(@harness.session_manager.job_id)
      return "error: no job runs this call" if me.nil?

      id = args["to"].to_s.delete("#").strip.to_i
      target = registry.job(id)
      return "error: no job ##{id} is retained" if target.nil?
      unless target.requester_id == me.id
        return "error: job ##{id} is not your peer - close only jobs you started"
      end

      # finish is the close: it ends the job, delivers the nil close to this
      # requester, and hands the job to the retention rule (trimmable from now on,
      # so its worker thread is released once it leaves the kept set).
      target.finish(nil)
      status(:info, "closed job ##{id}")
      "closed job ##{id} - it is no longer open and cannot be sent to"
    end
  end
end
