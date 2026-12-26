# frozen_string_literal: true

require "json"
require "fileutils"

require_relative "harness_error"
require_relative "session_locator"
require_relative "param_overrides"
require_relative "error_text"
require_relative "chain"
require_relative "harness_config"
require_relative "compactor"
require_relative "compact_archive"
require_relative "spill_reclaimer"

# Manages all session-related logic: prompt flow, compaction, rules file,
# model switching, and persistence (save/resume/list).
# Extracted from Harness to keep the LLM-call logic focused.
class SessionManager
  SESSION_FILE = SessionLocator::SESSION_FILE

  RULES_FILE   = "harness.md"

  # De-dups the pre-send and post-turn saves when the round trip is fast.
  AUTOSAVE_MIN_INTERVAL = 0.5

  # How often a live tool loop saves its own chain. A loop can run for an hour
  # without ever hitting pre-send or post-turn, so without this the whole loop's
  # work is unsaved until it ends.
  SAVE_DURING_LOOP_INTERVAL = 60.0

  # The soft tier's skip gate (issue #869): the post-reclaim number is a chars/4
  # ESTIMATE - the rewrite invalidates the server measurement - and chars/4 can
  # read tens of percent LOW on code-heavy text. So the estimate must clear the
  # trigger by this factor before the compaction is skipped: a wrongly skipped
  # compaction rides on to the context-exceeded backstop, a wrongly compacted
  # one costs only one summary request. doc/context_reclaim_design.md.
  RECLAIM_SKIP_HEADROOM = 1.5

  # A save writes this job's OWN jobs/<id>/session.json, never the foreground's.
  # The run's owner sets it; the main turn is job 0 (the default).
  attr_accessor :job_id

  # The Job that owns this harness (set by Job#attach_harness). A turn claims
  # the submits its queue is holding, at its request boundary (TurnRunner).
  # A harness with no job behind it (a unit-test harness) has none.
  attr_accessor :owner_job

  attr_reader :logger

  def initialize(
    harness,
    file_list,
    logger:
  )
    @logger = logger
    @harness     = harness
    @file_list   = file_list
    @locator     = harness.locator
    @rules_mtime = current_rules_mtime
    @last_autosave = 0
    @job_id = 0
    @save_lock = Mutex.new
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
    messages.each { |text, _kind| @harness.session.add_user(text) }
    @harness.session.add_user(relay_instruction(messages.size))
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
      kind == :peer ? @harness.report_unread_peer_message(text) : @harness.report_discarded_note(text)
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

    if @harness.settings.verbose
      # The system prompt (base + working dir + harness.md rules) is constant and
      # multi-KB; dumping it every turn buried the log (#705). Log a manifest -
      # each section's size plus the working directory - instead of the body.
      # Harness#system_prompt_manifest computes it; it never re-reads the files.
      logger.info "--- system --- #{@harness.system_prompt_manifest}"
      logger.info "--- user ---\n#{user_prompt}"
      config = @harness.model_config
      logger.info "--- #{config.active_profile_name} @ #{config.base_url} ---"
    end

    @harness.session.add_user(user_prompt)

    # Persist BEFORE sending so an in-flight prompt survives a mid-turn death.
    maybe_auto_save("pre-send")
    send_session(max_tool_iterations:)
  end

  # Resumes from the pending point the session ends on (unanswered prompt, or
  # a tool round killed mid-loop).
  def retry
    unless @harness.session.pending?
      raise HarnessError,
        "nothing to retry - the session ends on an answered reply (send a prompt first)"
    end

    # The previous attempt may have failed because the context was full:
    # compact first, then re-send.
    if @harness.session.auto_compact_due?(
      @harness.model_config.num_ctx || LLMClient::NUM_CTX,
      @harness.settings.compact_auto_threshold,
      reserved_tokens: @harness.settings.compact_reserved_tokens)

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

    logger.info "--- retry: re-sending session chain (#{@harness.session.chain.size} messages) ---"
    send_session
  end

  # A save with no saver saves nothing: a saver-less write would replace a
  # real multi-job system.json with a degenerate one-job record. The interval
  # only de-dups saves that repeat the same state; a caller that says NOW means
  # it (a compaction, which rewrites the whole chain) always writes.
  def maybe_auto_save(tag, force: false)
    return unless @harness.settings.auto_save_enabled?
    return if @harness.session.empty?

    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return if !force && now - @last_autosave < AUTOSAVE_MIN_INTERVAL

    @last_autosave = now
    begin
      save_session
      logger.info "auto-save (#{tag})"
    rescue StandardError => e
      Worker.emit(
        :warn,
        origin: :session_manager,
        content: "auto-save failed: #{ErrorText.label(e)}")
    end
  end

  # A tool loop can run for an hour without reaching pre-send or post-turn, so
  # the chain would sit unsaved for the whole loop. Called at each iteration's
  # safe point: it writes only when SAVE_DURING_LOOP_INTERVAL has passed, so a
  # long loop gets a steady cadence and a short one costs nothing extra.
  def maybe_save_during_loop
    return unless @harness.settings.auto_save_enabled?
    return if @harness.session.empty?

    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return if now - @last_autosave < SAVE_DURING_LOOP_INTERVAL

    @last_autosave = now
    begin
      save_job_session
      logger.info "auto-save (tool loop)"
    rescue StandardError => e
      Worker.emit(
        :warn,
        origin: :session_manager,
        content: "auto-save failed: #{ErrorText.label(e)}")
    end
  end

  # The fork that turns a chain into a summary lives in Compactor; it reads this
  # harness live, so a /model switch or a rebuilt tool registry reaches the next
  # compaction instead of being captured at startup.
  def compactor
    Compactor.new(
      client: @harness.client,
      tools_payload: @harness.tools_payload,
      max_words: @harness.settings.compact_max_size,
      logger:)
  end

  def compact_session
    before = @harness.session.chain.size
    # Message count alone understates the token reduction.
    context_before = @harness.context_indicator

    if @harness.session.conversation_size < 4
      raise HarnessError,
        "session too small to compact (need at least 4 conversation messages)"
    end

    # The FULL chain keeps the summary call a prefix of the live prompt.
    chain = @harness.session.chain

    # A callable suffix re-evaluates the CURRENT chain every frame.
    Worker.emit(
      :spinner_detail,
      origin: :session_manager,
      content: {
        message: "Compacting session (#{before} messages to summary)",
        suffix: -> { @harness.context_indicator_live }
      })

    summary_text = compactor.summarize(chain.to_a, Compactor::END_INSTRUCTION)
    # Park the conversation about to be replaced in the job's trace dir BEFORE
    # compact() mutates the chain (issue #611).
    trace_path = archive_compacted(@harness.session.chain.to_h_array[1..])
    @harness.session.compact(summary_text, recent_count: @harness.settings.compact_recent_messages)
    after = @harness.session.chain.size
    retained = [after - 3, 0].max

    # Dump the whole post-compaction chain so the summary itself is inspectable.
    log_retained_window(@harness.session.chain.to_a)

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
      context_line: @harness.context_indicator,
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
    chain   = @harness.session.chain
    window  = @harness.model_config.num_ctx || LLMClient::NUM_CTX
    trigger = compact_trigger_tokens

    return false if trigger.nil? || last_prompt_tokens.to_i < trigger

    # Guard an absurdly small window against a huge system prompt.
    return false if chain.size - 1 < 4

    # The soft tier (issue #869): evict stale spilled previews before
    # summarizing the whole world. This fires ONLY where the blunt compaction
    # fires, and a mid-chain REPLACE breaks the server's prompt prefix from the
    # evicted entry on - the same break the compaction it replaces would cause
    # (which also pays a forked summary request), so the reclaim never ADDS a
    # cache break. It skips the compaction only when the eviction got the chain
    # under the trigger WITH HEADROOM: the post-reclaim number is an estimate,
    # not a measurement, so it must clear the trigger by RECLAIM_SKIP_HEADROOM.
    # doc/context_reclaim_design.md.
    if reclaim_spilled_previews.positive?
      used = @harness.session.context_used
      return false if used && used[:tokens].to_i * RECLAIM_SKIP_HEADROOM < trigger
    end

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
        suffix: -> { @harness.context_indicator_live(chain.to_a) }
      })

    # The same #503 fallback applies here: the in-loop chain is the largest chain
    # a run ever holds, so it is the one most likely to reject its own summary call.
    summary_text = compactor.summarize(chain.to_a, Compactor::INLOOP_INSTRUCTION)
    new_chain = [
      Chain::System.new(content: @harness.session.system_prompt),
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

    @harness.session.chain.replace_with(new_chain)
    @harness.session.reset_stats
    @harness.session.flush_notes # pending notes must survive the compaction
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

  # The soft tier of context management (issue #869): evict the bodies of
  # stale tool results whose full text is already spilled to disk, so the
  # chain carries a pointer instead of a ~100 KB preview. The blunt compaction
  # stays the backstop and runs right after when the eviction does not get the
  # chain under the trigger. Returns how many entries were evicted.
  # Best-effort: a failure here must never break the turn that triggered it.
  def reclaim_spilled_previews
    reclaimer = SpillReclaimer.new(result_spill: @harness.result_spill)
    slots     = reclaimer.slots(@harness.session.chain.to_a)
    return 0 if slots.empty?

    count   = @harness.session.prune_spilled_results(slots)
    message = "context reclaim: evicted #{count} stale tool result(s) - " \
      "their full text stays in the spill files"
    logger.info message
    Worker.emit(:compact, origin: :session_manager, content: { message: })
    count
  rescue StandardError => e
    logger.warn "context reclaim failed: #{ErrorText.label(e)}"
    0
  end

  # Only the API TYPE is named here: the endpoint path is already in the
  # startup banner and printed by /model, and was the longest part of the line.
  def request_spinner_detail
    who = [@harness.model_config.active_profile_name.to_s.strip, api_type_label].reject(&:empty?)
    Worker.emit(
      :spinner_detail,
      origin: :session_manager,
      content: {
        message: who.empty? ? "Sending" : "Sending (#{who.join(' / ')})",
        suffix: @harness.request_wait_suffix
      })
  end

  def send_session(max_tool_iterations: nil)
    response = nil
    begin
      response = @harness.call_llm(max_tool_iterations:)
    rescue LLMError => e
      # A context-exceeded rejection: compact and re-send once (the pending
      # prompt and any mid-loop tool trail survive). Anything else re-raises.
      raise unless Compactor.context_exceeded?(e.message) &&
        @harness.session.conversation_size >= 4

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

      response = @harness.call_llm(max_tool_iterations:)
    end

    # harness.log is the authoritative record, so this is never gated on --verbose.
    log_response(reasoning: response[:reasoning], content: response[:content])

    reason = [response[:reasoning]].map { |m| m.to_s.strip }.reject(&:empty?).first
    Worker.emit(:plan, origin: :session_manager, content: reason) if reason

    content = response[:content].to_s
    Worker.emit(:response, origin: :session_manager, content:)

    @harness.emit_stats(response[:stats])

    # Persist the reply too, so a crash right after the response loses nothing.
    maybe_auto_save("post-turn")
    content
  end

  # Best-effort: a failure here must not break the prompt flow.
  def compact_if_due
    return unless @harness.session.auto_compact_due?(
      @harness.model_config.num_ctx || LLMClient::NUM_CTX,
      @harness.settings.compact_auto_threshold,
      reserved_tokens: @harness.settings.compact_reserved_tokens)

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
    @harness.compact_trigger_tokens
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
  # (issue #595). Best-effort: a harness double without a spill, or a failed
  # remove, must not fail the compaction that already succeeded.
  def prune_spills
    removed = @harness.result_spill.prune if @harness.respond_to?(:result_spill)
    return if removed.nil? || removed.empty?

    logger.info "spill files pruned: #{removed.size} (kept the newest " \
      "#{ResultSpill::DEFAULT_KEEP} or the configured output_spill_keep)"
  rescue SystemCallError => e
    logger.warn "spill prune failed: #{ErrorText.label(e)}"
  end

  # Park the messages a compaction drops from the chain in the job's trace dir,
  # then trim that dir to its newest window (issue #611). The path is reported so
  # the user can open the old chain; only the harness' save path writes it, the
  # model never reads it back. Best-effort: a harness without an archive, or a
  # failed write, must not fail a compaction that already succeeded. Returns the
  # saved path, or nil when nothing was written.
  def archive_compacted(conversation)
    return nil if conversation.nil? || conversation.empty?
    return nil unless @harness.respond_to?(:compact_archive)

    archive = @harness.compact_archive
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
    @harness.build_system_prompt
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
    @harness.session.update_system_prompt(new_prompt)
    logger.info "harness.md reloaded (mtime changed)"
    true
  end

  # -- Model management ----------------------------------------------------

  def active_profile
    find_profile(@harness.model_config.active_profile_id)
  end

  def vision?
    active_profile&.vision == true
  end

  # Active profile's mcp_images block, else config-level, else built-in defaults.
  def image_limits
    (active_profile&.mcp_images) ||
      @harness.model_config.mcp_image_limits ||
      HarnessConfig::MCP_IMAGE_LIMIT_DEFAULTS
  end

  def active_profile_name
    @harness.model_config.active_profile_name
  end

  def target_display
    backend = @harness.client.backend
    "#{backend.api_type} #{backend.endpoint_path}"
  end

  def switch_profile(profile_id)
    profile = find_profile(profile_id.to_s.strip)
    raise HarnessError, "no such profile '#{profile_id}' - list them with /models" if profile.nil?

    # The recent tok/s rate was measured against the server being left.
    @harness.forget_last_rate

    apply_profile(profile)
    profile
  end

  # The catalogue is run-wide static config; which profile this Harness is on
  # is live state owned here.
  def find_profile(id)
    @harness.settings.find_profile(id)
  end

  def apply_profile(profile)
    # Per-connection values land in THIS Harness' ModelConfig, never the
    # settings a sub-agent shares.
    @harness.model_config.apply_profile(profile)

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
      raise HarnessError,
        "session's profile '#{id}' is not configured anymore - reset to the default profile"
    end

    apply_profile(match)
  end

  # ParamOverrides owns the logic; this wires in one instance shared with the
  # /param and /model commands and persisted with the session.
  def param_overrides
    @param_overrides ||= ParamOverrides.new(
      @harness.model_config,
      profile: -> {
        find_profile(@harness.model_config.active_profile_id)
      })
  end

  def build_user_prompt(instruction)
    parts = []

    # Stated to the MODEL every turn while on (rebuilt here, not in the system
    # prompt, so it survives compaction and a rules re-read and vanishes when
    # off). Advisory only - it states an expectation, it gates no tool.
    if @harness.plan?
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

  # Saves only this job's own conversation file. system.json and the per-job
  # job.json/replay.json are the run owner's (SystemSaver#save_run): a per-job
  # writer would overwrite the foreground's grants and digests with its own.
  # Returns whether ANY file was written - a save whose files are already on
  # disk writes nothing (issue #766), and the callers log only a real save.
  #
  # issue #822: the run owner (save_run, the finish save, exit, /save) AND this
  # job's own worker (:save ask, auto-save) write these two files, and the
  # turn_live? guard between them is a sample, not a claim - so the read AND
  # the write are ONE critical section: the writers can neither tear a file
  # nor land a stale snapshot after a newer one.
  def save_job_session
    @save_lock.synchronize do
      session_h = @harness.session.to_h(@file_list)

      write_own_job_session(session_h)
    end
  end

  alias_method :save_session, :save_job_session

  def restore_session_profile(id)
    restore_active_profile(id)
  rescue HarnessError => e
    Worker.emit(:error, origin: :session_manager, content: e.message)

    profile = @harness.settings.active_profile
    apply_profile(profile) if profile
  end

  private

  # Two files, one save (#650): the chain in messages.json, the metadata in
  # session.json. The chain is written FIRST - a save interrupted between the two
  # leaves the newer chain on disk with metadata no older than it, which is the
  # recoverable direction; the reverse would resume a stale chain.
  def write_own_job_session(session_h)
    FileUtils.mkdir_p(@locator.job_dir(job_id))
    wrote_chain = write_json_if_changed(
      @locator.job_messages_file_path(job_id),
      Array(session_h[:messages]))
    wrote_meta = write_json_if_changed(
      @locator.job_session_file_path(job_id),
      job_session_json(session_h))

    wrote_chain || wrote_meta
  end

  # Each file is compared with what is ALREADY on disk and only a difference is
  # written: the heartbeat asks every interval, and a job whose chain did not
  # change would otherwise be rewritten with identical bytes every time (issue
  # #766). Comparing with DISK (not an in-memory digest) also repairs a file
  # deleted or edited behind the run's back. The return value says whether THIS
  # file was written, so the callers can log a save only when one happened.
  # The comparison is BYTE-wise (.b): binread is ASCII-8BIT, and == against a
  # UTF-8 string is false for non-ASCII content even when the bytes match.
  def write_json_if_changed(path, data)
    payload = JSON.generate(data)
    return false if File.file?(path) && File.binread(path) == payload.b

    File.write(path, payload)
    true
  end

  # Carries NO session_id: a job is named by its directory plus the id
  # system.json records (doc/session_layers_design.md), so the run UUID is never
  # duplicated in a job file. version/created_at are read unconditionally by
  # Session#restore, so a job restored from its own file must supply them.
  # The message chain is NOT here since #650: it lives in the job's own
  # messages.json, written beside this file, because it is ~82% of the bytes and
  # buries the metadata a human goes looking for.
  def job_session_json(session_h)
    {
      version: session_h[:version],
      created_at: session_h[:created_at],
      user_prompts: session_h[:user_prompts],
      last_stats: session_h[:last_stats],
      active_profile_id: @harness.model_config.active_profile_id,
      param_overrides: param_overrides.to_h
    }
  end

  # '' when the client has no backend (a stub).
  def api_type_label
    return "" unless @harness.client.respond_to?(:backend)

    (@harness.client.backend&.api_type).to_s.strip
  end
end
