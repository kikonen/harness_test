# frozen_string_literal: true

require_relative "turn_engine_error"
require_relative "session_locator"
require_relative "param_overrides"
require_relative "error_text"
require_relative "chain"
require_relative "harness_config"
require_relative "compactor"
require_relative "compact_archive"
require_relative "session_saver"

# Manages all session-related logic: prompt flow, compaction, rules file,
# model switching, and persistence (save/resume/list).
# Extracted from TurnEngine to keep the LLM-call logic focused.
class SessionManager
  SESSION_FILE = SessionLocator::SESSION_FILE

  RULES_FILE   = "harness.md"

  # The Job that owns this engine (set by Job#attach_turn_engine). A turn claims
  # the submits its queue is holding, at its request boundary (TurnRunner).
  # An engine with no job behind it (a unit-test engine) has none.
  attr_accessor :owner_job

  attr_reader :logger

  def initialize(
    turn_engine,
    file_list,
    logger:
  )
    @logger = logger
    @turn_engine = turn_engine
    @file_list   = file_list
    @locator     = turn_engine.locator
    @rules_mtime = current_rules_mtime
    # The persistence writer (#588): the two job files, the interval gates
    # and the #822 lock. param_overrides resolves lazily - the manager
    # builds the shared instance on first use, and the /param and /model
    # commands share it.
    @saver = SessionSaver.new(
      session: @turn_engine.session,
      file_list: @file_list,
      locator: @locator,
      settings: @turn_engine.settings,
      model_config: @turn_engine.model_config,
      param_overrides: -> { param_overrides },
      logger: @logger)
  end

  # The job whose files the saver writes; the SessionSaver owns the value
  # (the run's owner sets it - TurnEngine, TurnEngineFactory, SystemSaver).
  def job_id
    @saver.job_id
  end

  def job_id=(val)
    @saver.job_id = val
  end

  # The submits held for the job this turn runs on: ones that arrived while a
  # request of this turn was in flight, and ones left by a turn that died.
  # TurnRunner reads them at its request boundary and injects them as mid-turn
  # notes. A submit that arrives while the worker is IDLE is never seen here -
  # the worker runs it as a turn of its own.
  def take_held_notes
    job = owner_job
    return [] if job.nil?

    job.take_held_notes
  end

  # The held peer messages, for the IDLE half of the claim (Worker#start runs
  # an idle worker's held deliveries as a turn). A submit the user typed is NOT
  # included: an idle worker runs that as a turn of its own.
  def take_peer_messages
    job = owner_job
    return [] if job.nil?

    job.take_peer_messages
  end

  # The turn an IDLE job's worker runs for a peer message that arrived with no
  # live turn to inject it into. There is no user prompt: the peer's message IS
  # the input, so it enters the chain as the turn's own user message and the
  # model answers it as a turn of its own.
  def run_peer_messages
    messages = take_peer_messages
    return nil if messages.empty?

    # One faithful user entry per message that arrived, then a single framing
    # entry that states the relay's job once rather than repeating it inline in
    # each. The framing trails the messages so it is the last thing read.
    messages.each { |text, _kind| @turn_engine.session.add_user(text) }
    @turn_engine.session.add_user(relay_instruction(messages.size))
    # The reply is returned so the worker's relay round hands it back as the
    # round's value: a stays-open peer routes it to the peer it is answering
    # (JobRegistry#record), which is how a conversable sub-agent's follow-up
    # answer reaches its parent.
    send_session
  end

  # The directive that trails a relay's peer messages (last, so it is the
  # freshest thing a small model reads). It carries ONLY what the per-message
  # header does not: the peer entries already say who they are from, so this
  # just states the job - answer them IN FULL. It exists only because a tiny
  # model answered a bare relay with a 2-token stub ("From") and stopped
  # (e63caae8, #612); it is a behavioural guard, not labelling. Count-aware for
  # grammar only. doc/task_model_design.md.
  def relay_instruction(count)
    if count == 1
      "Reply in full to the agent message just above: carry out what it asks, " \
        "or present what it reports, in the conversation you are already in. " \
        "Do not answer with a fragment."
    else
      "Reply in full to the agent messages just above: carry out what they ask, " \
        "or present what they report, in the conversation you are already in. " \
        "Do not answer with a fragment."
    end
  end

  # A failed request leaves the prompt pending so #retry can re-send it.
  # What the queue still holds when a NEW prompt starts is not steering for it:
  # the worker would have run such a submit as its own turn, so what is left
  # here is the leftover of a turn that died before any request boundary could
  # inject it. It is reported, never smuggled into this prompt as a phantom
  # mid-turn note. /retry continues the same turn and never reaches this.
  # max_tool_iterations is a per-turn override a sub-agent supplies (its own
  # bound, not the foreground's); nil keeps the run-wide default.
  def run_prompt(instruction, max_tool_iterations: nil)
    take_held_notes.each do |text, kind|
      kind == :peer ? @turn_engine.report_unread_peer_message(text) : @turn_engine.report_discarded_note(text)
    end

    if check_rules_reload
      Worker.emit(
        :system,
        origin: :session_manager,
        content: { message: "harness.md reloaded - project rules updated" })
    end

    # Auto-compact BEFORE sending: a post-response compaction would race a
    # pending dialog for stdin and swallow the user's answer as a cancel.
    compact_if_due

    user_prompt = build_user_prompt(instruction)

    if @turn_engine.settings.verbose
      # The system prompt (base + working dir + harness.md rules) is constant and
      # multi-KB; dumping it every turn buried the log (#705). Log a manifest -
      # each section's size plus the working directory - instead of the body.
      # TurnEngine#system_prompt_manifest computes it; it never re-reads the files.
      logger.info "--- system --- #{@turn_engine.system_prompt_manifest}"
      logger.info "--- user ---\n#{user_prompt}"
      config = @turn_engine.model_config
      logger.info "--- #{config.active_profile_name} @ #{config.base_url} ---"
    end

    @turn_engine.session.add_user(user_prompt)

    # Persist BEFORE sending so an in-flight prompt survives a mid-turn death.
    maybe_auto_save("pre-send")
    send_session(max_tool_iterations:)
  end

  # Resumes from the pending point the session ends on (unanswered prompt, or
  # a tool round killed mid-loop).
  def retry
    unless @turn_engine.session.pending?
      raise TurnEngineError,
        "nothing to retry - the session ends on an answered reply (send a prompt first)"
    end

    # The previous attempt may have failed because the context was full:
    # compact first, then re-send.
    if @turn_engine.session.auto_compact_due?(
      @turn_engine.model_config.num_ctx || LLMClient::NUM_CTX,
      @turn_engine.settings.compact_auto_threshold,
      reserved_tokens: @turn_engine.settings.compact_reserved_tokens)

      Worker.emit(
        :compact,
        origin: :session_manager,
        content: { message: "context over threshold - compacting before retry..." })
      result = compact_session

      Worker.emit(
        :compact,
        origin: :session_manager,
        content: { message: "compact done: #{result[:before]} -> #{result[:after]} messages" })

      if result[:context_before] && result[:context_line]
        Worker.emit(
          :compact,
          origin: :session_manager,
          content: { label: "context", message: "#{result[:context_before]} -> #{result[:context_line]}" })
      end
    end

    logger.info "--- retry: re-sending session chain (#{@turn_engine.session.chain.size} messages) ---"
    send_session
  end

  # The save gates delegate to the SessionSaver (#588): the intervals, the
  # two job files and the #822 lock live there.
  def maybe_auto_save(tag, force: false)
    @saver.maybe_auto_save(tag, force:)
  end

  def maybe_save_during_loop
    @saver.maybe_save_during_loop
  end

  # The fork that turns a chain into a summary lives in Compactor; it reads this
  # engine live, so a /model switch or a rebuilt tool registry reaches the next
  # compaction instead of being captured at startup.
  def compactor
    Compactor.new(
      client: @turn_engine.client,
      tools_payload: @turn_engine.tools_payload,
      max_words: @turn_engine.settings.compact_max_size,
      logger:)
  end

  def compact_session
    before = @turn_engine.session.chain.size
    # Message count alone understates the token reduction.
    context_before = @turn_engine.context_indicator

    if @turn_engine.session.conversation_size < 4
      raise TurnEngineError,
        "session too small to compact (need at least 4 conversation messages)"
    end

    # The FULL chain keeps the summary call a prefix of the live prompt.
    chain = @turn_engine.session.chain

    # A callable suffix re-evaluates the CURRENT chain every frame.
    Worker.emit(
      :spinner_detail,
      origin: :session_manager,
      content: {
        message: "Compacting session (#{before} messages to summary)",
        suffix: -> { @turn_engine.context_indicator_live }
      })

    summary_text = compactor.summarize(chain.to_a, Compactor::END_INSTRUCTION)
    # Park the conversation about to be replaced in the job's trace dir BEFORE
    # compact() mutates the chain (issue #611).
    trace_path = archive_compacted(@turn_engine.session.chain.to_h_array[1..])
    @turn_engine.session.compact(summary_text, recent_count: @turn_engine.settings.compact_recent_messages)
    after = @turn_engine.session.chain.size
    retained = [after - 3, 0].max

    # Dump the whole post-compaction chain so the summary itself is inspectable.
    log_retained_window(@turn_engine.session.chain.to_a)

    # The previews that cited the oldest spills just left the chain.
    prune_spills

    logger.info "session compacted: #{before} to #{after} messages " \
      "(summary: #{summary_text.length} chars, #{retained} recent retained)"

    # Report the resulting context size without a follow-up request.
    {
      summary: summary_text,
      before:,
      after:,
      retained:,
      context_before:,
      context_line: @turn_engine.context_indicator,
      trace_path:
    }
  end

  # Summarizes the session's full working chain (mid-turn tool trail included)
  # into one hand-off, with NO verbatim tail. The chain is not a parameter: the
  # session owns it and this method is its writer, so a caller cannot hand over
  # one chain and compact another. The compacted form is persisted immediately,
  # so a crash mid-loop resumes with the complete summarized history. Returns
  # true when compaction ran (the caller must then drop loop state such as
  # loop_warning_injected).
  def check_inloop_compaction(last_prompt_tokens)
    chain   = @turn_engine.session.chain
    window  = @turn_engine.model_config.num_ctx || LLMClient::NUM_CTX
    trigger = compact_trigger_tokens

    return false if trigger.nil? || last_prompt_tokens.to_i < trigger

    # Guard an absurdly small window against a huge system prompt.
    return false if chain.size - 1 < 4

    Worker.emit(
      :compact,
      origin: :session_manager,
      content: { message: "context at #{last_prompt_tokens}/#{window} tokens (trigger #{trigger}) - in-loop compaction..." })

    # Re-points the already-running spinner with one :spinner_detail.
    Worker.emit(
      :spinner_detail,
      origin: :session_manager,
      content: {
        message: "Compacting session mid-task (summarizing full work trail)",
        suffix: -> { @turn_engine.context_indicator_live(chain.to_a) }
      })

    # The same #503 fallback applies here: the in-loop chain is the largest chain
    # a run ever holds, so it is the one most likely to reject its own summary call.
    summary_text = compactor.summarize(chain.to_a, Compactor::INLOOP_INSTRUCTION)
    new_chain = [
      Chain::System.new(content: @turn_engine.session.system_prompt),
      Chain::User.new(
        content: "This is a summary of our previous conversation:\n\n#{summary_text}"),
      Chain::Assistant.new(
        content: "Understood. I have the context from our previous conversation. " \
          "How can I help you continue?"),
      Chain::User.new(
        content: "Continuing the in-progress task from the summary above. " \
          "Do not repeat steps that are already completed - " \
          "pick up where it left off.")
    ]
    before = chain.size

    # Park the full work trail leaving the chain (issue #611) BEFORE the
    # replace, which drops it from the live chain and the next save.
    archive_compacted(chain.to_h_array[1..])

    @turn_engine.session.chain.replace_with(new_chain)
    @turn_engine.session.reset_stats
    @turn_engine.session.flush_notes # pending notes must survive the compaction
    log_retained_window(chain.to_a)

    # The whole work trail - every spill path it named - is now only in the summary.
    prune_spills

    logger.info "in-loop compaction: #{before} -> #{chain.size} messages " \
      "(summary: #{summary_text.length} chars)"
    # The chain was just REPLACED by a summary: this is the one moment a save is
    # never redundant, so it is forced past the de-dup interval.
    maybe_auto_save("in-loop compact", force: true)
    true
  rescue StandardError => e
    # A failed compaction must not abort a healthy turn: the next request
    # hits the server-side limit and the context-exceeded path recovers.
    Worker.emit(
      :warn,
      origin: :session_manager,
      content: "in-loop compaction failed: #{ErrorText.label(e)} - keeping the existing chain")
    false
  end

  # Only the API TYPE is named here: the endpoint path is already in the
  # startup banner and printed by /model, and was the longest part of the line.
  def request_spinner_detail
    who = [@turn_engine.model_config.active_profile_name.to_s.strip, api_type_label].reject(&:empty?)
    Worker.emit(
      :spinner_detail,
      origin: :session_manager,
      content: {
        message: who.empty? ? "Sending" : "Sending (#{who.join(' / ')})",
        suffix: @turn_engine.request_wait_suffix
      })
  end

  def send_session(max_tool_iterations: nil)
    response = nil
    begin
      response = @turn_engine.call_llm(max_tool_iterations:)
    rescue LLMError => e
      # A context-exceeded rejection: compact and re-send once (the pending
      # prompt and any mid-loop tool trail survive). Anything else re-raises.
      raise unless Compactor.context_exceeded?(e.message) &&
        @turn_engine.session.conversation_size >= 4

      Worker.emit(
        :compact,
        origin: :session_manager,
        content: { message: "context window exceeded - compacting and re-sending..." })

      result = compact_session

      Worker.emit(
        :compact,
        origin: :session_manager,
        content: { message: "compact done: #{result[:before]} -> #{result[:after]} messages, retrying..." })

      if result[:context_before] && result[:context_line]
        Worker.emit(
          :compact,
          origin: :session_manager,
          content: { label: "context", message: "#{result[:context_before]} -> #{result[:context_line]}" })
      end

      response = @turn_engine.call_llm(max_tool_iterations:)
    end

    # context.log is the authoritative record, so this is never gated on --verbose.
    log_response(reasoning: response[:reasoning], content: response[:content])

    reason = [response[:reasoning]].map { |m| m.to_s.strip }.reject(&:empty?).first
    Worker.emit(:plan, origin: :session_manager, content: reason) if reason

    content = response[:content].to_s
    Worker.emit(:response, origin: :session_manager, content:)

    @turn_engine.emit_stats(response[:stats])

    # Persist the reply too, so a crash right after the response loses nothing.
    maybe_auto_save("post-turn")
    content
  end

  # Best-effort: a failure here must not break the prompt flow.
  def compact_if_due
    return unless @turn_engine.session.auto_compact_due?(
      @turn_engine.model_config.num_ctx || LLMClient::NUM_CTX,
      @turn_engine.settings.compact_auto_threshold,
      reserved_tokens: @turn_engine.settings.compact_reserved_tokens)

    trigger = compact_trigger_tokens
    Worker.emit(
      :compact,
      origin: :session_manager,
      content: { message: "context over #{trigger} tokens (trigger) - auto-compacting session..." })

    result = compact_session

    Worker.emit(
      :compact,
      origin: :session_manager,
      content: { message: "auto-compact done: #{result[:before]} -> #{result[:after]} messages" })

    if result[:context_before] && result[:context_line]
      Worker.emit(
        :compact,
        origin: :session_manager,
        content: { label: "context", message: "#{result[:context_before]} -> #{result[:context_line]}" })
    end
  rescue => e
    Worker.emit(
      :warn,
      origin: :session_manager,
      content: "auto-compact failed: #{ErrorText.label(e)} - try /compact manually")
  end

  def compact_trigger_tokens
    @turn_engine.compact_trigger_tokens
  end

  def log_response(reasoning:, content:)
    logger.info "--- reasoning ---\n#{log_text_or_none(reasoning)}"
    logger.info "--- response ---\n#{log_text_or_none(content)}"
  end

  def log_text_or_none(text)
    s = text.to_s.strip
    s.empty? ? "(none)" : text.to_s
  end

  # The system prompt is identical every compaction, so it is skipped; content
  # is logged in full because the summary is exactly what is being inspected.
  def log_retained_window(messages)
    lines = messages.reject { |m| m.is_a?(Chain::System) }.map do |m|
      %(#{m.role}:\n#{m.content.to_s})
    end
    logger.info "retained after compaction:\n" + lines.join("\n")
  end

  # Compaction is when a spill stops being reachable: the tool result that named
  # its path leaves the chain, and only the summary's prose may still cite it.
  # So the job's spill dir is trimmed to its newest window here and nowhere else
  # (issue #595). Best-effort: a failed remove must not fail the compaction that
  # already succeeded.
  def prune_spills
    removed = @turn_engine.result_spill.prune
    return if removed.nil? || removed.empty?

    logger.info "spill files pruned: #{removed.size} (kept the newest " \
      "#{ResultSpill::DEFAULT_KEEP} or the configured output_spill_keep)"
  rescue SystemCallError => e
    logger.warn "spill prune failed: #{ErrorText.label(e)}"
  end

  # Park the messages a compaction drops from the chain in the job's trace dir,
  # then trim that dir to its newest window (issue #611). The path is reported so
  # the user can open the old chain; only the harness' save path writes it, the
  # model never reads it back. Best-effort: a failed write must not fail a
  # compaction that already succeeded. Returns the saved path, or nil when
  # nothing was written.
  def archive_compacted(conversation)
    return nil if conversation.nil? || conversation.empty?

    archive = @turn_engine.compact_archive
    path    = archive.write(conversation)
    pruned  = archive.prune
    Worker.emit(
      :compact,
      origin: :session_manager,
      content: { label: "trace", message: "previous chain saved to #{path}" })
    logger.info "compaction trace saved: #{path}" \
      "#{pruned.empty? ? '' : " (#{pruned.size} older trace(s) pruned)"}"
    path
  rescue SystemCallError, JSON::GeneratorError => e
    Worker.emit(
      :warn,
      origin: :session_manager,
      content: "could not save compaction trace: #{ErrorText.label(e)}")
    nil
  end

  def build_system_prompt
    @turn_engine.build_system_prompt
  end

  def current_rules_mtime
    path = File.join(@locator.workdir, RULES_FILE)
    File.file?(path) ? File.mtime(path) : nil
  end

  # Rebuild the system prompt and update the session in-place when harness.md changed.
  def check_rules_reload
    mtime = current_rules_mtime
    return false if mtime == @rules_mtime

    @rules_mtime   = mtime
    new_prompt     = build_system_prompt
    @turn_engine.session.update_system_prompt(new_prompt)
    logger.info "harness.md reloaded (mtime changed)"
    true
  end

  # -- Model management ----------------------------------------------------

  def active_profile
    find_profile(@turn_engine.model_config.active_profile_id)
  end

  def vision?
    active_profile&.vision == true
  end

  # Active profile's mcp_images block, else config-level, else built-in defaults.
  def image_limits
    (active_profile&.mcp_images) ||
      @turn_engine.model_config.mcp_image_limits ||
      HarnessConfig::MCP_IMAGE_LIMIT_DEFAULTS
  end

  def active_profile_name
    @turn_engine.model_config.active_profile_name
  end

  def target_display
    backend = @turn_engine.client.backend
    "#{backend.api_type} #{backend.endpoint_path}"
  end

  def switch_profile(profile_id)
    profile = find_profile(profile_id.to_s.strip)
    raise TurnEngineError, "no such profile '#{profile_id}' - list them with /models" if profile.nil?

    # The recent tok/s rate was measured against the server being left.
    @turn_engine.forget_last_rate

    apply_profile(profile)
    profile
  end

  # The catalogue is run-wide static config; which profile this TurnEngine is on
  # is live state owned here.
  def find_profile(id)
    @turn_engine.settings.find_profile(id)
  end

  def apply_profile(profile)
    # Per-connection values land in THIS TurnEngine' ModelConfig, never the
    # settings a sub-agent shares.
    @turn_engine.model_config.apply_profile(profile)

    # A profile change resets parameters; re-apply overrides so a /model
    # switch does not silently undo /param tweaks made this session.
    param_overrides.restore!
  end

  def restore_active_profile(id)
    return if id.nil?

    id = id.to_s.strip
    return if id.empty?

    match = find_profile(id)
    unless match
      raise TurnEngineError,
        "session's profile '#{id}' is not configured anymore - reset to the default profile"
    end

    apply_profile(match)
  end

  # ParamOverrides owns the logic; this wires in one instance shared with the
  # /param and /model commands and persisted with the session.
  def param_overrides
    @param_overrides ||= ParamOverrides.new(
      @turn_engine.model_config,
      profile: -> {
        find_profile(@turn_engine.model_config.active_profile_id)
      })
  end

  def build_user_prompt(instruction)
    parts = []

    # Stated to the MODEL every turn while on (rebuilt here, not in the system
    # prompt, so it survives compaction and a rules re-read and vanishes when
    # off). Advisory only - it states an expectation, it gates no tool.
    if @turn_engine.plan?
      parts << "## Planning mode (advisory)\n\n" \
        "Planning mode is ON. Draft and iterate a plan with plan.add before " \
        "modifying code, and keep it in the durable store. Do not rush to edit " \
        "files: agree the approach first."
    end

    # The working directory is no longer restated per turn (#601) - it rides in
    # the system message once. The turn is just the user's instruction, trimmed.
    parts << instruction.to_s.strip
    parts.join("\n\n")
  end

  # WHERE a session lives is SessionLocator's knowledge.
  def session_file_path = @locator.system_file_path

  def save_job_session
    @saver.save_job_session
  end

  alias_method :save_session, :save_job_session

  def restore_session_profile(id)
    restore_active_profile(id)
  rescue TurnEngineError => e
    Worker.emit(:error, origin: :session_manager, content: e.message)

    profile = @turn_engine.settings.active_profile
    apply_profile(profile) if profile
  end

  private

  def api_type_label
    @turn_engine.client.backend&.api_type.to_s.strip
  end
end
