# frozen_string_literal: true

require_relative "error_text"
require_relative "chain"
require_relative "turn_engine_error"
require_relative "output_budget"

# A read-only round over a sub_agent job the registry built: its own chain and
# its own restricted tool set. The TOOL LOOP IS NOT ITS OWN - it drives the same
# shared turn engine the foreground runs (TurnEngine#call_llm -> TurnRunner), so a
# sub-agent logs its tool calls the same way and reaches a dialog through the
# same request protocol as every other job. SubAgent itself is only the thin
# orchestrator: inject the instruction, bound the round (its own iteration cap),
# clamp the findings, and turn a mid-loop failure into a partial value.
#
# It runs ON THE JOB'S OWN WORKER THREAD (the job arrives with a worker, and the
# work is posted as a turn), so the asking turn keeps running while this reads.
#
# Every exit path delivers, because the requester waits for a value: a round
# that raised and delivered nothing would leave the parent's claim waiting.
# The delivery is the job's :done result (Job#finish routes it to the
# requester's inbox), so nothing here needs a reply channel of its own.
# Design: doc/task_model_design.md, Phase 1 pins (tools:readonly,
# return:findings, iters:config).
class SubAgent
  # Bound on a sub-agent's own tool loop. The foreground's
  # max_tool_iterations is deliberately NOT reused: a peer that reads on
  # someone else's behalf gets its own bound. A config 'sub_agents.limits' entry
  # for the job's launch kind overrides it; this constant is the built-in
  # fallback when that kind (or the key) is unconfigured.
  DEFAULT_MAX_ITERATIONS = 12

  # Findings are a summary, not a file dump: the point of a sub-agent is that
  # the asking context stays small, so the cap is enforced in code rather than
  # asked of the model. Overridable per launch kind by config (same as the
  # iteration cap); this is the fallback.
  DEFAULT_MAX_FINDINGS = 2000

  attr_reader :job, :instruction

  def initialize(job:, instruction:, max_iterations: nil, max_findings: nil)
    @job            = job
    @instruction    = instruction.to_s
    # Production launchers pass neither cap, so the bound comes from config
    # 'sub_agents.limits' keyed by this job's LAUNCH (:explore / :spawn, the
    # same axis 'models' uses), falling back to that map's :default entry and
    # then to the built-in constant. An explicit keyword still wins (specs).
    @max_iterations = cap(max_iterations, :max_iterations, DEFAULT_MAX_ITERATIONS)
    @max_findings   = cap(max_findings, :max_findings, DEFAULT_MAX_FINDINGS)
  end

  def turn_engine
    job.turn_engine
  end

  # One round over the job's own chain, driven by the SHARED turn engine. Returns
  # the findings text; a failure returns an error value rather than raising out
  # here, so the requester always gets something it can read.
  def run
    missing_agent! if turn_engine.nil?

    findings =
      begin
        # run_prompt runs the full shared turn (add the instruction, the tool
        # loop, compaction, logging) and commits the whole answer to the chain,
        # so a follow-up round continues from it (issue #677). The two overrides
        # it passes are the only sub-agent-specific parts of the turn: its own
        # iteration bound. The stream posture is NOT its call - a turn streams
        # only for the run's foreground job (TurnEngine#stream?), which this is not.
        @chain = turn_engine.session.chain
        clamp(
          turn_engine.session_manager.run_prompt(
            @instruction, max_tool_iterations: @max_iterations))
      rescue StandardError => e
        # A request that died mid-loop still answers the ask: what was already
        # read is reported as partial rather than lost.
        partial_findings(e)
      end
    findings
  end

  private

  # The cap for one key: an explicit keyword, else the config budget for this
  # job's launch kind, else the built-in default. A kind with no entry (or a
  # key absent from its entry) leaves nil here and falls to the constant.
  def cap(explicit, key, default)
    (explicit || limits_for_launch[key] || default).to_i
  end

  # The configured budget for this job's launch kind. The map is keyed by
  # SUB_AGENT_MODEL_TYPES (explore / spawn / default); a job whose launch has no
  # entry (a /jobs-added sub_agent, launch nil) reads the :default entry. A
  # engine-less job (the missing-agent path) has no settings and reads empty.
  def limits_for_launch
    settings = @job.turn_engine&.settings
    return {} unless settings.respond_to?(:sub_agent_limits)

    limits = settings.sub_agent_limits || {}
    limits.fetch(@job.launch, limits[:default] || {})
  end

  # A job with no agent has no chain to build and nothing was learned, so this
  # is the one failure that must reach the caller instead of becoming a value.
  def missing_agent!
    raise TurnEngineError, "sub agent job ##{job.id} has no agent"
  end

  # The chain this round already read, as a value the requester can act on.
  def partial_findings(error)
    findings_or_error(error)
  end

  # A round that died with tool work already done hands back what it learned,
  # named as partial; a round that died before any work has nothing to say.
  def findings_or_error(error)
    label = ErrorText.label(error)
    learned = @chain&.any? { |m| m.is_a?(Chain::ToolResult) }
    return "error: #{label}" unless learned

    results = @chain.select { |m| m.is_a?(Chain::ToolResult) }
    trail   = results.map { |m| m.content.to_s }.join("\n")
    clamp("#{label} - partial findings from #{results.length} tool result(s):\n#{trail}")
  rescue StandardError
    "error: #{label}"
  end

  def clamp(text)
    text = text.to_s.strip
    return "error: the sub agent produced no findings" if text.empty?
    return text if text.length <= @max_findings

    # Head+tail like OutputBudget.fit/read_capped (#537): the header is at the
    # head and the decision/failure block at the tail, so a head-only cut drops
    # the conclusion. The meter stays char-based for now; #622 owns changing it.
    tail_chars = (@max_findings * (1 - OutputBudget::HEAD_RATIO)).floor
    head_chars = @max_findings - tail_chars
    dropped    = text.length - @max_findings
    "#{text[0, head_chars]}\n... (sub-agent findings truncated: #{dropped} chars " \
      "omitted from the middle of #{text.length}) ...\n#{text[-tail_chars..]}"
  end
end
