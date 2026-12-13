# frozen_string_literal: true

require_relative "../tool"
require_relative "../agent_stats"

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
        description: "Lists the OPEN peer jobs THIS agent started - the ones " \
          "still messageable with agent.send - with id, kind, status, lifetime, " \
          "and the model/reasoning/context each peer runs on. Finished/closed " \
          "peers are not listed (they can no longer be " \
          "messaged). It shows only your own peers - never another agent's. " \
          "Re-queries the run, so it is correct even after compaction.",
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

      # Only OPEN peers: the model's actionable set. A finished/closed peer cannot
      # be messaged, and listing it here wastes the very context #618 saves - dead
      # history belongs to the human /jobs history view, not this roster.
      open = registry.jobs.select { |job| job.requester_id == me.id && !job.finished? }
      return "you have no open peer jobs" if open.empty?

      lines = open.map do |job|
        lifetime = job.closes_on_done? ? "one-off" : "conversable"
        cells = [job.kind, job.status, lifetime]
        harness = job.harness
        model = AgentStats.model_of(harness)
        reason = AgentStats.reason_of(harness)
        ctx = AgentStats.ctx_of(harness)
        cells << "model=#{model}" unless model.empty?
        cells << "reason=#{reason}" unless reason.empty?
        cells << "ctx=#{ctx}" unless ctx.empty?
        "job ##{job.id} (#{cells.join(', ')})"
      end
      "your open peer jobs (message these with agent.send):\n" + lines.join("\n")
    end
  end
end
