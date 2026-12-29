# frozen_string_literal: true

require_relative "../tool"
require_relative "../sub_agent"

module Tools
  # agent.spawn - start a CONVERSABLE sub-agent job and hand back its handle
  # (issue #286 Step B, Increment 2). It is agent.explore's shape with one change
  # of lifetime: the peer is launched :spawn, so its round's :done does NOT close
  # it (Job#closes_on_done?) - it stays open for the next message. The first
  # answer still arrives asynchronously as a delivery in the requester's own
  # inbox, never as this tool's return value: waiting here would freeze the
  # asking worker, the one shape the message-return design rules out
  # (doc/task_model_design.md). Follow-up sends (agent.send) and close are later
  # increments; the stay-open lifetime is explicit-close-only, no idle timeout.
  class AgentSpawnTool < Tool
    def initialize(turn_engine, logger:)
      @turn_engine = turn_engine
      super(
        name: "agent.spawn",
        description: "Starts one sub-agent as a CONVERSABLE job of its " \
          "own and returns its handle at once - it does not wait. Unlike " \
          "agent.explore, this peer stays open after answering: it is a job you " \
          "can message again, not a one-off. Its first findings arrive as a " \
          "message naming the job that sent them - answer them in the turn that " \
          "receives them. Use it for a sub-agent you may want to follow up with.",
        parameters: {
          type: "object",
          properties: {
            instruction: {
              type: "string",
              description: "What the sub-agent should find out (one focused task)"
            },
            write: {
              type: "boolean",
              description: "Launch this peer as the WRITING sub-agent, so it may " \
                "create and change files instead of only reading them. Use it when " \
                "you divide work and this peer owns a piece end to end. Off by " \
                "default: a reading ask stays read-only."
            }
          },
          required: ["instruction"],
        },
        logger:)
    end

    def execute(args)
      instruction = args["instruction"].to_s.strip
      writer = args["write"] == true
      # The ask is a boolean; the row it means is in config/tool_manifests.yml.
      type = writer ? :sub_agent_writer : nil
      return "error: agent.spawn needs an instruction" if instruction.empty?

      registry = @turn_engine.registry
      return "error: no registry - this run cannot start a job" if registry.nil?

      requester = registry.job(@turn_engine.session_manager.job_id)
      return "error: no job runs this call" if requester.nil?

      # The block takes its job from its ARGUMENT, not the `peer` local: the
      # round can run the instant spawn_job posts it, before the local is set
      # (issue #825).
      peer = nil
      begin
        peer = registry.spawn_job(
          kind: :sub_agent,
          requester:,
          launch: :spawn,
          type:,
          mission: instruction) do |job|
          SubAgent.new(job:, instruction:).run
        end
      rescue JobRegistry::NestingLimitError => e
        return "error: #{e.message}"
      end
      return "error: this run has no job builder" if peer.nil?

      # Record the ask so the answer arrives in the parent labelled with the
      # question it answers (a follow-up round reuses this peer's own ask).
      requester.note_asked(peer.id, instruction)

      role = writer ? "writer peer" : "read-only sub-agent"
      status(:info, "job ##{peer.id} spawned (conversable): #{instruction[0, 60]}")
      "job ##{peer.id} started (#{role}, stays open for follow-up). " \
        "Its findings arrive as a message from job ##{peer.id} - " \
        "do not wait for them here."
    end
  end
end
