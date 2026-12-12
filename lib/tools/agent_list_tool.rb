# frozen_string_literal: true

require_relative "../tool"

module Tools
  # agent.list - the roster of the peer jobs THIS job started (issue #286 Step B,
  # Increment 3). It is parent-scoped: only jobs whose requester is this job, so a
  # model never sees a sibling or another parent's children. It answers "which
  # conversable peers do I still have open, and what are they doing" - the handle
  # agent.spawn returned, re-queried rather than remembered, so it survives a
  # compaction that would otherwise have dropped the handle text. (doc/task_model_design.md)
  class AgentListTool < Tool
    def initialize(harness, logger:)
      @harness = harness
      super(
        name: "agent.list",
        description: "Lists the sub-agent jobs THIS agent started and their " \
          "state (id, kind, status, lifetime), so you can find a conversable peer " \
          "to send a follow-up to. It shows only your own peers - never another " \
          "agent's. Re-queries the run, so it is correct even after compaction.",
        parameters: {
          type: "object",
          properties: {},
        },
        logger:)
    end

    def execute(_args)
      registry = @harness.registry
      return "error: no registry - this run tracks no jobs" if registry.nil?

      me = registry.job(@harness.session_manager.job_id)
      return "error: no job runs this call" if me.nil?

      children = registry.jobs.select { |job| job.requester_id == me.id }
      return "you have no peer jobs of your own" if children.empty?

      lines = children.map do |job|
        lifetime = job.closes_on_done? ? "one-off" : "stays open"
        "job ##{job.id} (#{job.kind}, #{job.status}, #{lifetime})"
      end
      "your peer jobs:\n" + lines.join("\n")
    end
  end
end
