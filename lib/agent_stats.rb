# frozen_string_literal: true

# The per-agent cells the job roster shares: which model profile a job's OWN agent
# runs, its reasoning effort, and its context use. Three views read these and must
# not drift apart - the human /jobs live list, the /jobs history (snapshotted at
# trim by JobRegistry::HistoryEntry), and the model-facing agent.list (issue #617).
# Each reader works only from a harness that actually carries the source - a real
# Harness does; a retired job or a read-only stand-in double may not - so a light
# harness yields "" rather than raising, and no view fabricates a value it cannot
# read.
module AgentStats
  module_function

  def model_of(harness)
    return "" unless harness.respond_to?(:model_config) && harness.model_config

    harness.model_config.active_profile_name.to_s
  end

  def reason_of(harness)
    return "" unless harness.respond_to?(:session_manager) && harness.session_manager
    return "" unless harness.session_manager.respond_to?(:param_overrides)

    harness.session_manager.param_overrides.reasoning_effort_display.to_s
  end

  def ctx_of(harness)
    return "" unless harness.respond_to?(:session) && harness.respond_to?(:model_config)

    used = harness.session&.context_used
    return "" if used.nil?

    window = harness.model_config.num_ctx.to_i
    window.positive? ? "#{used[:tokens]}/#{window}" : used[:tokens].to_s
  end
end
