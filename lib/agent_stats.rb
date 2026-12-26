# frozen_string_literal: true

# The per-agent cells the job roster shares: which model profile a job's OWN agent
# runs, its reasoning effort, and its context use. Three views read these and must
# not drift apart - the human /jobs live list, the /jobs history (snapshotted at
# trim by JobRegistry::HistoryEntry), and the model-facing agent.list (issue #617).
# Callers pass Job#harness: a real Harness - which always carries the source - or
# nil for a retired job (the job detaches its harness), so a nil harness yields ""
# and no view fabricates a value it cannot read.
module AgentStats
  module_function

  def model_of(harness)
    config = harness&.model_config
    return "" if config.nil?

    config.active_profile_name.to_s
  end

  def reason_of(harness)
    manager = harness&.session_manager
    return "" if manager.nil?

    manager.param_overrides.reasoning_effort_display.to_s
  end

  def ctx_of(harness)
    return "" if harness.nil?

    used = harness.session&.context_used
    return "" if used.nil?

    window = harness.model_config.num_ctx.to_i
    window.positive? ? "#{used[:tokens]}/#{window}" : used[:tokens].to_s
  end
end
