# frozen_string_literal: true

require "json"

require_relative "error_text"
require_relative "harness_error"
require_relative "output_budget"
require_relative "text_normalizer"

# A read-only explore round over a sub_agent job the registry built: its own
# chain, its own bounded loop, its own restricted tool set. It runs ON THE
# JOB'S OWN WORKER THREAD (the job arrives with a worker, and the work is
# posted as a turn), so the asking turn keeps running while this reads.
#
# Every exit path delivers, because the requester waits for a value: a round
# that raised and delivered nothing would leave the parent's claim waiting.
# The delivery is the job's :done result (Job#finish routes it to the
# requester's inbox), so nothing here needs a reply channel of its own.
# Design: doc/task_model_design.md, Phase 1 pins (tools:readonly,
# return:findings, iters:config).
class SubAgent
  # Phase-1 cap on a sub-agent's own tool loop. The foreground's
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

  def harness
    job.harness
  end

  # One bounded tool loop over the sub-agent's own chain. Returns the findings
  # text; a failure returns an error value rather than raising out here, so the
  # requester always gets something it can read.
  def run
    missing_agent! if harness.nil?

    findings = begin
      round
    rescue StandardError => e
      # A request that died mid-loop still answers the ask: what was already
      # read is reported as partial rather than lost.
      partial_findings(e)
    end
    report(findings)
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
  # harness-less job (the missing-agent path) has no settings and reads empty.
  def limits_for_launch
    settings = @job.harness&.settings
    return {} unless settings.respond_to?(:sub_agent_limits)

    limits = settings.sub_agent_limits || {}
    limits.fetch(@job.launch, limits[:default] || {})
  end

  # A job with no agent has no chain to build and nothing was learned, so this
  # is the one failure that must reach the caller instead of becoming a value.
  def missing_agent!
    raise HarnessError, "sub agent job ##{job.id} has no agent"
  end

  def round
    # The round runs over THIS job's own session chain, not a private array, so a
    # conversable peer's follow-up (a :relay round over the same session) sees what
    # this round read and answered - one chain, not two (issue #677). The session
    # already carries the system message, so the chain still opens on it.
    session = harness.session
    session.add_user(@instruction)
    messages = session.messages
    @messages = messages
    payload = harness.tools_payload
    registry = harness.tool_registry
    iteration = 0

    loop do
      iteration += 1
      if iteration > @max_iterations
        raise HarnessError,
          "sub agent exceeded its iteration limit (#{@max_iterations})"
      end

      # A sub-agent request is always buffered: the streaming posture belongs to
      # the foreground turn, and a background job has no spinner to feed.
      data    = harness.client.chat(messages, tools: payload, stream: false)
      message = data[:choices][0][:message]
      record_usage(data)

      if message[:tool_calls]
        names = message[:tool_calls].map { |tc| tc[:function][:name] }.join(", ")
        report("iteration #{iteration}: #{names}")
        session.add_assistant_message(
          {
            role: "assistant",
            content: message[:content],
            tool_calls: message[:tool_calls]
          })
        message[:tool_calls].each do |tc|
          messages << tool_result(registry, tc)
        end
        next
      end

      # Commit the final answer to the chain so a follow-up round continues from
      # it rather than from the last tool result.
      answer = message[:content].to_s
      session.add_assistant(answer) unless answer.strip.empty?
      return clamp(answer)
    end
  end

  # No TurnRunner here, so the loop records usage into its own session for ctx.
  def record_usage(data)
    usage = data[:usage]
    return if usage.nil? || usage[:prompt_tokens].to_i <= 0

    harness.session.record_stats(usage:)
  end

  # The chain this round already read, as a value the requester can act on.
  def partial_findings(error)
    findings_or_error(error)
  end

  # A round that died with tool work already done hands back what it learned,
  # named as partial; a round that died before any work has nothing to say.
  def findings_or_error(error)
    label = ErrorText.label(error)
    learned = @messages&.any? { |m| m[:role] == "tool" }
    return "error: #{label}" unless learned

    results = @messages.select { |m| m[:role] == "tool" }
    trail   = results.map { |m| m[:content].to_s }.join("\n")
    clamp("#{label} - partial findings from #{results.length} tool result(s):\n#{trail}")
  rescue StandardError
    "error: #{label}"
  end

  def tool_result(registry, call)
    name = call[:function][:name]
    tool = registry.get(name)
    content =
      if tool.nil?
        "error: no such tool #{name.inspect} in this sub-agent's tool set"
      else
        args = tool.normalize_arguments(parse_arguments(call[:function][:arguments]))
        # Route through the SAME budget + spill path the foreground turn uses
        # (#619): an uncapped read/search result would otherwise grow this
        # sub-agent's OWN chain toward the token wall OutputBudget keeps every
        # agent off. It also honours the already-capped file.read mark, so a
        # tool that capped its own read is not capped twice.
        harness.tool_call_runner.budget_tool_result(
          name, TextNormalizer.normalize(tool.execute(args)), harness.tool_call_ports)
      end
    { role: "tool", tool_call_id: call[:id], content: }
  rescue StandardError => e
    { role: "tool", tool_call_id: call[:id], content: "error: #{ErrorText.label(e)}" }
  end

  def parse_arguments(raw)
    return {} if raw.nil? || raw.to_s.strip.empty?
    return raw if raw.is_a?(Hash)

    JSON.parse(raw.to_s)
  rescue JSON::ParserError
    {}
  end

  # The round's progress as events on the ONE queue: stored in this job's own
  # buffer (readable through /jobs), never printed over the foreground turn.
  def report(text)
    return if text.to_s.strip.empty?

    job.push_event(type: :text, origin: :sub_agent, content: text.to_s)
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
