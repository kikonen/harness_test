# frozen_string_literal: true

require_relative "../tool"
require_relative "../sub_agent"

module Tools
  # agent.explore - start a read-only sub-agent job and hand back its handle
  # (issue #286, Phase 1). The tool NEVER waits: the parent's turn keeps
  # running, and the findings arrive later as a delivery in the parent's own
  # inbox, injected at the parent's next request boundary as a message labelled
  # with the sending job. Waiting here would freeze the asking worker, which is
  # the one shape the message-return design cannot use (doc/task_model_design.md).
  class AgentExploreTool < Tool
    def initialize(turn_engine, logger:)
      @turn_engine = turn_engine
      super(
        name: "agent.explore",
        description: "Starts one sub-agent as a job of its own and returns " \
          "its handle at once - it does not wait. The sub-agent has its own message " \
          "chain and, unless write is set, a read-only tool set (no write, no " \
          "delete, no shell) plus the run's MCP server tools: it reads code, " \
          "summarises modules and checks how something is used, and returns " \
          "SHORT FINDINGS rather than file contents. Use it for reading you would " \
          "otherwise pull into your own context. Its findings arrive as a message " \
          "naming the job that sent them - answer them in the turn that receives them.",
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

      return "error: agent.explore needs an instruction" if instruction.empty?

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
          launch: :explore,
          type:,
          mission: instruction) do |job|
          SubAgent.new(job:, instruction:).run
        end
      rescue JobRegistry::NestingLimitError => e
        return "error: #{e.message}"
      end
      return "error: this run has no job builder" if peer.nil?

      # Record the ask so the answer arrives in the parent labelled with the
      # question it answers. Without it an idle parent's relay turn sees only a
      # bare findings line and a small model answers it lazily (issue #612).
      requester.note_asked(peer.id, instruction)

      role = writer ? "writer sub-agent" : "read-only sub-agent"
      status(:info, "job ##{peer.id} exploring: #{instruction[0, 60]}")
      "job ##{peer.id} started (#{role}, its own job). " \
        "Its findings arrive as a message from job ##{peer.id} - " \
        "do not wait for them here."
    end
  end
end
