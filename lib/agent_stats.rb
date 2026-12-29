# frozen_string_literal: true

# The per-agent cells the job roster shares: which model profile a job's OWN agent
# runs, its reasoning effort, and its context use. Three views read these and must
# not drift apart - the human /jobs live list, the /jobs history (snapshotted at
# trim by JobRegistry::HistoryEntry), and the model-facing agent.list (issue #617).
# Callers pass Job#turn_engine: a real TurnEngine - which always carries the source - or
# nil for a job that never attached one, so a nil engine yields "" and no view
# fabricates a value it cannot read.
module AgentStats
  module_function

  def model_of(turn_engine)
    config = turn_engine&.model_config
    return "" if config.nil?

    config.active_profile_name.to_s
  end

  def reason_of(turn_engine)
    manager = turn_engine&.session_manager
    return "" if manager.nil?

    manager.param_overrides.reasoning_effort_display.to_s
  end

  def ctx_of(turn_engine)
    return "" if turn_engine.nil?

    used = turn_engine.session&.context_used
    return "" if used.nil?

    window = turn_engine.model_config.num_ctx.to_i
    window.positive? ? "#{used[:tokens]}/#{window}" : used[:tokens].to_s
  end
end
