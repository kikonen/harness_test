# frozen_string_literal: true

require_relative "../tool"

module Tools
  # agent.send - send a follow-up message to a conversable peer THIS job started
  # (issue #286 Step B, Increment 4). It is the chat half: the text is posted as a
  # delivery on the target's own queue, never run here, so the asking worker is
  # never frozen. The target's live worker takes it as a :relay round, and that
  # round's answer routes back to THIS job the same way a peer's first answer did
  # (JobRegistry#record delivers a stays-open job's reply to its requester).
  #
  # Parent-only: target must name this job as its requester, so an agent cannot
  # message a peer it did not start (a sibling or another parent's child). This is
  # the counterpart to agent.list, which finds the id to send to.
  class AgentSendTool < Tool
    def initialize(turn_engine, logger:)
      @turn_engine = turn_engine
      super(
        name: "agent.send",
        description: "Sends a message to a sub-agent peer you started (agent.spawn) " \
          "and returns at once - it does not wait. The peer stays open, so it can " \
          "answer and you can send again; its reply arrives as a message from that " \
          "job in a later turn. You can only message your own peers.",
        parameters: {
          type: "object",
          properties: {
            to: {
              type: "integer",
              description: "The peer job id to message (from agent.spawn / agent.list)"
            },
            text: {
              type: "string",
              description: "The message to send the peer"
            }
          },
          required: %w[to text],
        },
        logger:)
    end

    def execute(args)
      text = args["text"].to_s.strip
      return "error: agent.send needs text" if text.empty?

      registry = @turn_engine.registry
      return "error: no registry - this run cannot message a job" if registry.nil?

      me = registry.job(@turn_engine.session_manager.job_id)
      return "error: no job runs this call" if me.nil?

      id = args["to"].to_s.delete("#").strip.to_i
      target = registry.job(id)
      return "error: no job ##{id} is retained" if target.nil?
      unless target.requester_id == me.id
        return "error: job ##{id} is not your peer - message only jobs you started"
      end

      # A finished peer has no live worker to answer, and delivering onto its queue
      # would strand it as an un-trimmable live peer (retention keeps whatever still
      # owes a delivery). Reject it instead of promising a reply that never comes.
      if target.finished?
        return "error: job ##{id} is closed - it is no longer a live peer"
      end

      # Deliver, do not run: the target's own worker takes a :relay round and its
      # answer comes back to this job (the stays-open :done routing already exists).
      target.deliver(text, from: me.id)
      # Record this send as the ask THIS job is waiting on, so the peer's answer
      # arrives labelled with the message it answers rather than the original spawn
      # instruction. Without it a follow-up answer reads as if it answered the
      # first question (issue #677).
      me.note_asked(target.id, text)
      status(:info, "sent to job ##{id}: #{text[0, 60]}")
      "queued for job ##{id} - its reply arrives as a message from job ##{id} " \
        "in a later turn"
    end
  end
end
