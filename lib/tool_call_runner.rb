# frozen_string_literal: true

require "json"

require_relative "turn_engine_error"
require_relative "error_text"
require_relative "chain"
require_relative "image_delivery"
require_relative "llm_client"
require_relative "output_budget"
require_relative "safety_check"
require_relative "worker"
require_relative "command_allowlist"
require_relative "text_normalizer"
require_relative "tool"
require_relative "tool_result"

# The tool-call half of a turn, cut off from TurnEngine (issue #582): it OWNS the
# step counter and the truncation budget, and reaches the run only through the
# narrow ports TurnRunner hands it, so nothing here reads back into TurnEngine.
# The ports: logger, settings, tool_registry, session, client (a callable),
# model_config, file_list, spill_reader, text_tool_call_parser, tool_wait_suffix.
class ToolCallRunner
  # The two NORMAL ends of an answer; every other value a server reports
  # ('length', 'content_filter', one this harness has never seen) gets a line.
  # What each endpoint reports: doc/truncation_design.md.
  FINISH_EXPECTED = %w[stop tool_calls].freeze

  attr_reader :logger

  def initialize(logger:)
    @logger = logger

    # The "step N" label is a monotonic counter over the owning TurnEngine' whole
    # job, not the per-turn loop counter: a turn that restarts (retry, a context
    # re-send, or continuing after an interrupt) must not re-issue step numbers
    # already on the console (issue #577).
    @step_number = 0
  end

  # The ids of the calls this runner began and has no result for (#813): an
  # interrupt inside a tool leaves exactly one here, and the chain repair reads
  # the record to tell the model which call actually ran. Frozen, so a reader
  # cannot reach the runner's own.
  def started_call_ids
    (@started_calls || []).dup.freeze
  end

  # The record is spent once the chain has answered those calls, so a later round
  # reusing a call id cannot inherit this batch's "it ran" (#813).
  def clear_started_calls
    @started_calls = nil
  end

  # A parse failure on a truncated call is reported as truncation - the honest
  # cause - not a malformed call the model is invited to repeat.
  def execute(
    tool_call,
    ports,
    truncated: false,
    options: {}
  )
    func_name = tool_call[:function][:name]
    args, parse_error = parse_arguments(tool_call[:function][:arguments])
    if parse_error
      logger.warn "tool #{func_name} arguments did not parse (#{parse_error})"
      if truncated
        return "error: the response was cut off by the token budget before " \
          "this call's arguments arrived complete, so the call was NOT " \
          "executed. Re-send it as a SMALLER call (shorter content / " \
          "fewer options)."
      end
      return "error: tool call arguments are not valid JSON (#{parse_error})"
    end

    tool = ports.tool_registry.get(func_name)
    unless tool
      return "error: unknown tool '#{func_name}'"
    end

    unwrapped = tool.normalize_arguments(args)
    if unwrapped != args
      logger.info "tool #{func_name} arguments arrived wrapped in an " \
        "extra 'arguments' key - unwrapped"
    end
    args = unwrapped

    announce(func_name, ports)
    call_id = next_call_id
    emit_tool_call(:start, call_id, func_name)

    # The MODEL's id, not the call-N above: the chain repair matches on it. Marked
    # before the tool runs and unmarked when it returns or fails - an Interrupt (a
    # StopSignal) unwinds past both on purpose, and the mark it leaves is the only
    # record that this call really ran (#813).
    mark_started(tool_call[:id])
    begin
      # Call-scoped options are a generic bag the batch owner fills per call (issue
      # #658 packs a dialog's batch slot into it). They are splatted into the call, so
      # a tool receives only the keywords it declares; an empty bag is no keyword at
      # all, leaving every non-participating tool called exactly as before.
      result = tool.execute(args, **options)
      unmark_started(tool_call[:id])
      logger.info "tool #{func_name} → #{OutputBudget.log_excerpt(result)}"
      # A ToolResult is normalized where its text is built and carries raw image
      # bytes beside it; flattening the object to #to_s would lose the images.
      text = result.is_a?(ToolResult) ? result : TextNormalizer.normalize(result)
      emit_tool_call(:end, call_id, func_name, succeeded: true, text:)
      budget_result(func_name, text, ports)
    rescue => e
      unmark_started(tool_call[:id])
      logger.error ErrorText.detailed(e, "tool #{func_name} failed")
      emit_tool_call(:end, call_id, func_name, succeeded: false, text: ErrorText.label(e))
      "error: #{ErrorText.label(e)}"
    end
  end

  # A String passes through; a ToolResult goes to ImageDelivery, which names each
  # image's fate and returns the base64 a vision request carries.
  def result_message(tool_call, raw, delivery, _ports)
    content = raw.to_s
    images  = nil
    if raw.is_a?(ToolResult)
      decisions = delivery.plan(raw)
      content = append_notes(content, delivery.describe(decisions))
      payloads = delivery.inlineable?(decisions).map do |decision|
        {
          mime_type: decision.image.mime_type,
          base64: ImageDelivery.base64_of(decision)
        }
      end
      images = payloads unless payloads.empty?
      log_image_decision(tool_call[:function][:name], decisions)
    end

    Chain::ToolResult.new(tool_call_id: tool_call[:id], content:, images:)
  end

  # Buffered so it survives the transient tool result and reaches the chain on commit.
  def capture_note(tool_call, result, ports)
    return unless tool_call[:function][:name] == "session.note"
    return unless result.is_a?(String) && result.start_with?("ok: noted")

    args, parse_error = parse_arguments(tool_call[:function][:arguments])
    if parse_error
      logger.warn "session.note arguments did not parse " \
        "(#{parse_error}) - note not buffered"
      return
    end
    ports.session.add_note(args["text"])
  rescue StandardError
    # A malformed note must never break the turn.
  end

  def emit_step(message, ports, iteration: nil, max_iteration: nil)
    return if step_display_disabled?(ports)

    context = step_context(ports)
    log_response(message[:reasoning], message[:content], logger)

    first_line = ->(key) {
      [message[key]].map { |m|
        m.to_s.strip
      }.reject(&:empty?).first
    }
    reason  = first_line.call(:reasoning)
    content = first_line.call(:content)

    tools = message[:tool_calls].map { |tc| tc[:function][:name] }
    # One ROLE per event so UI::Renderer does not regex markers back out; only
    # the number and call count are emitted here, "step"/"[]" are the
    # renderer's words. The number is the job-wide counter, not the turn-local
    # iteration (issue #577).
    @step_number += 1
    # The log gets the same percentage the console shows, so "when was context
    # burned" is answerable from the session log after the run (issue #586).
    iter = iteration && max_iteration ? " iter #{iteration}/#{max_iteration}" : ""
    logger.info "step #{@step_number} ctx #{context ? "#{context[:pct]}%" : "n/a"}#{iter}"
    Worker.emit(
      :step_label,
      origin: :turn_engine,
      content: {
        number: @step_number,
        calls: tools.size,
        context:,
        iteration: iteration && { n: iteration, max: max_iteration }
      })
    Worker.emit(:plan, origin: :turn_engine, content: reason) if reason
    Worker.emit(:interstitial, origin: :turn_engine, content:) if content
    Worker.emit(:tool_plan, origin: :turn_engine, content: tools.join(", "))
  end

  def step_number
    @step_number
  end

  # Only 'length' makes the tool round report truncation, not a malformed call.
  def truncated_by_finish_reason?(data, iteration, ports)
    reason = data[:finish_reason]
    return false if reason.nil? || FINISH_EXPECTED.include?(reason)

    message =
      if reason == "length"
        "response cut off by the token budget (iteration #{iteration}, " \
          "#{budget_note(data, ports)})"
      else
        "finish reason '#{reason}' (iteration #{iteration})"
      end
    logger.warn message
    Worker.emit(:warn, origin: :turn_engine, content: message)
    reason == "length"
  end

  # An unset key means the server's own default is what cut the answer.
  def budget_note(data, ports)
    limit = [
      ports.model_config.max_tokens,
      ports.model_config.num_predict
    ].map(&:to_i).find(&:positive?)
    parts = []
    completion = data.dig(:usage, :completion_tokens)
    parts << "#{completion} completion tokens" if completion
    parts << (limit ? "limit #{limit}" : "no token limit configured (server default)")
    parts.join(", ")
  end

  # SafetyCheck never touches Session, so a batch check cannot trigger compaction.
  def precheck_batch_safety(message_calls, ports)
    return nil unless ports.settings.command_safety_check

    # YOLO consumes no verdicts, so pre-checking it pays for a forked round trip.
    if ports.settings.yolo?
      logger.info "safety pre-check skipped (YOLO consumes no verdicts)"
      return nil
    end

    commands = batch_run_commands(message_calls, ports)
    return nil if commands.size < 2

    unapproved = commands.reject { |c| tool_allowlist(ports).allowed?(c) }
    return nil if unapproved.size < 2

    skipped = commands.size - unapproved.size
    if skipped.positive?
      logger.info "safety pre-check: #{skipped} allowlisted commands skipped"
    end

    logger.info "safety pre-check (#{unapproved.size} shell.run in batch)"
    Tool.push_status(
      label: "safety",
      verdict: :info,
      message: "checking #{unapproved.size} commands before the consent dialog...")

    Worker.emit(
      :spinner_detail,
      origin: :turn_engine,
      content: { message: "Model safety check (#{unapproved.size} commands)" })

    ports.settings.safety_verdicts = SafetyCheck.run(
      ports.client.call,
      ports.session.chain.to_a,
      unapproved,
      tools: ports.tool_registry.to_openai,
      logger:)
  rescue StandardError => e
    logger.info "safety pre-check failed (#{ErrorText.label(e)}) " \
      "- continuing without verdicts"
    nil
  end

  # Fires only for a text-shaped call with no resolvable name (a recoverable
  # one is parsed and run by the loop first).
  def warn_unresolved_text_tool_call?(content, ports)
    return false unless ports.text_tool_call_parser.text_call?(content)

    msg = "the model wrote a tool call as text the turn_engine could not run " \
      "(no structured tool call was returned and its name matched no tool) " \
      "- it was NOT run. Re-send the request; the model may need the " \
      "call asked differently."

    logger.warn "text-shaped tool call in response (issue #461) - NOT executed\n" \
      "-----text_tool_call-----\n#{content}\n----------------"

    Worker.emit(:warn, origin: :turn_engine, content: msg)
    true
  end

  # Log-only variant: the user-facing warn is left to the re-issue path.
  def log_unresolved_text_tool_call?(content, ports)
    return false unless ports.text_tool_call_parser.text_call?(content)

    logger.warn "text-shaped tool call in response (issue #461) - NOT executed\n" \
      "-----text_tool_call-----\n#{content}\n----------------"
    true
  end

  # The cap + spill one tool result must pass through before it enters a chain.
  # A caller that builds its own tool result OUTSIDE this runner - a sub-agent's
  # read loop (#619) - calls this so its results are bounded by the same
  # OutputBudget + spill the foreground turn uses, instead of bypassing them and
  # growing its own chain toward the token wall the budget keeps every agent off.
  def budget_tool_result(name, result, ports)
    budget_result(name, result, ports)
  end

  private

  def log_response(reasoning, content, logger)
    logger.info "--- reasoning ---\n#{log_text_or_none(reasoning)}"
    logger.info "--- response ---\n#{log_text_or_none(content)}"
  end

  def log_text_or_none(text)
    s = text.to_s.strip
    s.empty? ? "(none)" : s
  end

  def announce(name, ports)
    Worker.emit(
      :spinner_detail,
      origin: :turn_engine,
      content: { message: name, suffix: ports.tool_wait_suffix })
  end

  # The tool boundary as an event: a control type, so the console keeps drawing
  # the tool's own status line and only an ACP client reads this off the inbox.
  def emit_tool_call(phase, call_id, name, succeeded: nil, text: nil)
    content = { phase:, call_id:, name:, succeeded: }
    content[:text] = OutputBudget.log_excerpt(text) if text
    Worker.emit(:tool_call, origin: name, content:)
  end

  # A call's start and end are paired by this, not by the model's own id: those
  # are not guaranteed unique across rounds.
  def next_call_id
    @call_seq = (@call_seq || 0) + 1
    "call-#{@call_seq}"
  end

  # On record from the moment its tool begins: an interrupt unwound leaves no
  # result for it, and this mark is what says it ran (#813).
  def mark_started(call_id)
    return if call_id.nil?

    (@started_calls ||= []) << call_id
  end

  def unmark_started(call_id)
    @started_calls&.delete(call_id)
  end

  # The harness' spill plumbing is a port, not a back reference.
  def budget_result(name, result, ports)
    return result if result.is_a?(ToolResult)

    if (capped = spill_read_result?(name, result))
      return capped
    end

    text = result.to_s
    fit  = OutputBudget.fit(text, limit: ports.output_result_bytes)
    return text unless fit.truncated?

    @result_seq = (@result_seq || 0) + 1
    spill       = ports.result_spill.call.write(name, @result_seq, text)
    capped      = fit.text + OutputBudget.notice(fit.bytes_dropped, spill:)
    # The size named is the size the chain actually receives: naming fit.text
    # alone understated it by the notice, which is what made a capped result look
    # wrong-sized in the log (issue #606).
    logger.warn "tool #{name} result #{text.bytesize} B capped to " \
      "#{capped.bytesize} B (#{spill || 'not spilled'})"
    capped
  end

  # The mark FileReadTool#read_spilled sets: returns the stripped text, or nil.
  def spill_read_result?(name, result)
    return nil unless name == "file.read" && result.is_a?(String)
    return nil unless result.start_with?(ResultSpill::ALREADY_CAPPED_MARK)

    result[ResultSpill::ALREADY_CAPPED_MARK.length..]
  end

  def append_notes(text, notes)
    return text if notes.to_s.empty?
    return notes if text.to_s.empty?

    "#{text}\n#{notes}"
  end

  # Logged inline or not: "the model cannot see it" matters when an answer looks
  # blind to a screenshot.
  def log_image_decision(tool_name, decisions)
    decisions.each do |d|
      detail = d.inline? ? "inlined" : "#{d.mode} (#{d.reason})"
      logger.info "tool #{tool_name} image: #{d.image.mime_type} " \
        "#{d.image.byte_size}B -> #{detail}"
    end
  end

  # [args, nil] or [{}, err]: rescuing straight to {} hides a call that lost shape.
  def parse_arguments(raw)
    return [{}, nil] if raw.nil? || raw.to_s.strip.empty?

    [JSON.parse(raw), nil]
  rescue JSON::ParserError => e
    [{}, e.message]
  rescue StandardError => e
    [{}, ErrorText.label(e)]
  end

  # Must match the runner's auto-approve exactly: same list, same matching.
  def tool_allowlist(ports)
    CommandAllowlist.new(
      ports.file_list.workdir,
      file: CommandAllowlist::TOOL_FILENAME,
      logger: @logger)
  end

  # Duplicates stay: the batch order must remain intact.
  def batch_run_commands(message_calls, ports)
    calls = Array(message_calls)
    calls.filter_map do |tc|
      next unless tc.dig(:function, :name) == "shell.run"

      args, parse_error = parse_arguments(tc.dig(:function, :arguments))
      if parse_error
        logger.warn "shell.run arguments did not parse (#{parse_error}) - " \
          "this command is NOT safety pre-checked"
        next
      end
      tool = ports.tool_registry.get("shell.run")
      args = tool ? tool.normalize_arguments(args) : args
      args["command"].to_s
    end.reject(&:empty?)
  end

  def step_display_disabled?(ports)
    ENV.fetch("HARNESS_STEP_DISPLAY", "") == "off" || ports.settings.step_display == false
  end

  # The context burned at the moment this step started, so a step line shows WHEN
  # context is spent rather than only what the spinner said between steps (issue #586).
  # The window is the model config's own (num_ctx, else the client default) because a
  # model switch mid-job changes it; a percentage measured against the OLD window would
  # misread a step taken after the switch.
  def step_context(ports)
    used = ports.session.context_used
    return nil if used.nil?

    window = ports.model_config.num_ctx || LLMClient::NUM_CTX
    return nil if window.to_i <= 0

    tokens = used[:tokens]
    pct    = (tokens.to_f / window * 100).round
    { tokens:, window:, pct: }
  end
end
