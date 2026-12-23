# frozen_string_literal: true

require "time"

require_relative "session_file_cache"
require_relative "llm/usage_stats"

# The session IS the working chain: a failed turn keeps its rounds so /retry
# resumes from that point. The file list is part of the session state and
# travels with it (#to_h / #restore).

class Session
  UUID_RE = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  FILE_CACHE_KEY = "file_cache"

  # Rough chars-per-token ratio used only for fallback context estimates.
  EST_CHARS_PER_TOKEN = 4

  attr_reader :messages, :created_at, :system_prompt,
              :last_reasoning, :file_cache

  # A conversation has no identity: the run's owner names it by the session
  # directory its files live under (SessionLocator), never by a value it carries.
  def initialize(system_prompt, file_cache:)
    @system_prompt = system_prompt
    @created_at    = Time.now
    @user_prompts  = 0
    @last_stats    = nil
    @last_reasoning = nil
    @file_cache    = file_cache
    @messages      = [system_message]
    @token_anchor  = nil
  end

  def empty?
    @messages.size == 1
  end

  # True when the chain ends on an unfinished turn: an unanswered user
  # message, a tool result with no follow-up, or an assistant with tool_calls
  # that never produced results.
  def pending?
    last = @messages.last
    case last[:role]
    when "user" then true
    when "tool" then true
    else last[:role] == "assistant" && Array(last[:tool_calls]).any?
    end
  end

  # The tool_calls no tool result ever answered. A round appends its results as
  # the batch runs, so a round that unwound mid-batch stops with calls beside no
  # result - and a chain asking about a call with no result is one the server
  # rejects (#792).
  #
  # ONE batch is open at a time, on the LAST assistant message carrying calls: a
  # later round cannot begin without this one closed first. A result can only
  # FOLLOW its call, so only what comes after the batch can answer it - reading
  # the whole chain would let an earlier batch's result stand in for a later call
  # that reuses its id. The batch is not the chain's END either: a prompt saved
  # before its own request went out leaves it mid-chain.
  def unanswered_tool_calls
    index = @messages.rindex do |msg|
      msg[:role] == "assistant" && Array(msg[:tool_calls]).any?
    end
    return [] if index.nil?

    answered = @messages[(index + 1)..].each_with_object({}) do |msg, ids|
      ids[msg[:tool_call_id]] = true if msg[:role] == "tool"
    end
    Array(@messages[index][:tool_calls]).reject { |call| answered.key?(call[:id]) }
  end

  # Close the calls an interrupted round left open, so the chain that is sent
  # carries a result for every call it asks about. A result is inserted BESIDE
  # its own call, not appended: a chain the user has already moved on from (a
  # prompt after an abort) would otherwise carry a tool message after a user
  # message, the shape the server rejects anyway. +note+ is what the model is
  # told about a call that never ran. Returns how many calls were closed.
  def close_unanswered_calls(note:)
    open = unanswered_tool_calls
    return 0 if open.empty?

    open.each do |call|
      result = { role: "tool", tool_call_id: call[:id], content: note }
      @messages.insert(result_slot(call[:id]), result)
    end
    open.size
  end

  def add_user(content)
    @messages << { role: "user", content: }
    @user_prompts += 1
    self
  end

  # Buffered until commit; a tool-call trail is transient but the note must
  # survive into the chain.
  def add_note(text)
    text = text.to_s.strip
    return if text.empty?

    (@notes ||= []) << text
    self
  end

  # Called at every commit point so facts survive /retry.
  def flush_notes
    return unless (@notes || []).any?

    @notes.each { |t| @messages << { role: "system", content: "Note: #{t}" } }
    @notes = []
  end

  def add_assistant(content)
    @messages << { role: "assistant", content: }
    self
  end

  # tool_calls stay verbatim so a killed mid-turn run keeps the round it made.
  def add_assistant_message(message)
    @messages << message
    self
  end

  def record_stats(stats)
    @last_stats = stats
  end

  # The chain prefix the server saw, frozen so compaction cannot invalidate it.
  # Call from Harness#call_llm before appending this response, so the anchor
  # always describes exactly what the server counted.
  def record_prompt_tokens(tokens, chain_size)
    return unless tokens.to_i.positive?

    prefix = @messages[0, chain_size]
    @token_anchor = { tokens: tokens.to_i, size: chain_size, prefix: prefix&.freeze }
  end

  def record_reasoning(reasoning)
    @last_reasoning = reasoning.to_s.strip.empty? ? nil : reasoning
    self
  end

  # Without this, auto_compact_due? re-trips on the pre-compaction prompt_tokens.
  def reset_stats
    @last_stats     = nil
    @last_reasoning = nil
    # The compacted chain no longer starts with the anchor's prefix.
    @token_anchor   = nil
    self
  end

  def clear
    @messages     = [system_message]
    @user_prompts = 0
    @last_stats   = nil
    @last_reasoning = nil
    @notes        = []
    @token_anchor = nil
    @file_cache.clear_all
    @created_at = Time.now
    self
  end

  # harness.md is re-read live; the first chain message must follow it.
  def update_system_prompt(new_prompt)
    @system_prompt = new_prompt
    @messages[0][:content] = new_prompt
    self
  end

  # The retained window never begins on a `tool` message: an orphaned tool
  # result without its assistant tool_calls would fail the API. @file_cache
  # is deliberately untouched - a compacted file is still the same file.
  def compact(summary_text, recent_count:)
    conversation = @messages[1..]
    recent = nil
    if recent_count > 0 && conversation.size > recent_count
      recent = conversation.last(recent_count)
      recent = recent.drop_while { |m| m[:role] == "tool" }
    end

    @messages = [
      system_message,
      { role: "user", content: "This is a summary of our previous conversation:\n\n#{summary_text}" },
      { role: "assistant", content: "Understood. I have the context from our previous conversation. How can I help you continue?" }
    ]
    @messages.concat(recent) if recent && !recent.empty?
    (@notes || []).each { |t| @messages << { role: "system", content: "Note: #{t}" } }
    @notes = []
    @last_stats = nil
    @last_reasoning = nil
    self
  end

  # The LAST call's prompt_tokens is the true size: each call's prompt already
  # carries the history, so summing iterations would overcount.
  def context_used
    if @last_stats
      if @last_stats[:prompt_tokens].to_i > 0
        return { tokens: @last_stats[:prompt_tokens], estimated: false }
      end
      usage = @last_stats[:usage] || {}
      if usage[:prompt_tokens].to_i > 0
        return { tokens: usage[:prompt_tokens], estimated: false }
      end
    end

    conversation = @messages[1..]
    return nil if conversation.nil? || conversation.empty?

    context_estimate
  end

  def context_estimate
    conversation = @messages[1..]
    return nil if conversation.nil? || conversation.empty?

    { tokens: anchored_estimate(@messages), estimated: true }
  end

  # The CURRENT chain's size, not just the last request's: a tool loop keeps
  # appending tool results AFTER the call that measured them, so context_used
  # lags the size the NEXT request will carry - which is what in-loop
  # compaction then reports (issue #624). Display consumers read this; the
  # compaction TRIGGER logic still reads the server-measured numbers.
  def context_current
    measured = context_used
    return measured if @token_anchor.nil?

    tokens = anchored_estimate(@messages)
    return measured if tokens.nil? || tokens <= measured[:tokens].to_i

    { tokens:, estimated: true }
  end

  # Images are counted as their base64 length: an uncounted 1.6 MB data URI
  # is four times a 65536-token window and would never trigger compaction.
  def estimate_tokens(messages)
    chars = messages.sum do |m|
      m[:content].to_s.length + image_chars(m)
    end
    (chars / EST_CHARS_PER_TOKEN).ceil
  end

  def image_chars(message)
    Array(message[:images]).sum do |img|
      (img[:base64] || img["base64"]).to_s.length
    end
  end

  # Anchors to the last server-measured prefix because chars/4 disagrees
  # with the server's tokenizer by tens of percent. Without an anchor it
  # degrades to the raw estimate.
  def anchored_estimate(messages)
    anchor = @token_anchor
    if anchor && messages.size >= anchor[:size] &&
       anchor[:prefix] && messages.first(anchor[:size]) == anchor[:prefix]
      new_msgs = messages[anchor[:size]..]
      return anchor[:tokens] + estimate_tokens(new_msgs)
    end

    estimate_tokens(messages)
  end

  def context_pct(window_size)
    used = context_used
    return nil if used.nil? || window_size.to_i <= 0

    (used[:tokens].to_f / window_size * 100).round
  end

  def auto_compact_due?(window_size, threshold_pct, reserved_tokens: nil)
    used = context_used
    return false if used.nil? || window_size.to_i <= 0

    used[:tokens] >= compact_trigger(window_size, threshold_pct, reserved_tokens:)
  end

  def compact_trigger(window_size, threshold_pct, reserved_tokens: nil)
    trigger = (window_size * (threshold_pct.to_f / 100.0)).ceil
    reserve = reserved_tokens.to_i
    if reserve.positive? && reserve < window_size
      trigger = [trigger, [window_size - reserved_tokens, 0].max].min
    end
    trigger
  end

  def conversation_size
    @messages.size - 1
  end

  # process_id and session_id are RUN facts the caller supplies: Session is the
  # per-LLM conversation and knows neither the OS process nor the session
  # directory the run owns, so both are passed in and only displayed here; nil
  # (the default) shows no row.
  def summary(process_id: nil, session_id: nil, tag: nil)
    counts = Hash.new(0)
    @messages.each { |m| counts[m[:role]] += 1 }

    items = []
    items << { field: "Session id", value: session_id.to_s } if session_id
    items << { field: "Tag", value: tag } if tag
    items << { field: "Session started", value: created_at.strftime("%Y-%m-%d %H:%M:%S") }
    items << { field: "Messages", value: "#{@messages.size} total" }
    counts.each { |role, n| items << { field: role, value: n.to_s } }
    items << { field: "User prompts", value: @user_prompts.to_s }
    items << {
      field: "Pending prompt",
      value: pending? ? "yes (last request failed - use /retry)" : "no"
    }
    items << { field: "Process id", value: process_id.to_s } if process_id
    if @last_stats
      usage = @last_stats[:usage]
      parts = ["#{@last_stats[:elapsed_seconds]}s, #{@last_stats[:iterations]} iteration(s)"]
      if usage && usage[:total_tokens] > 0
        parts << "#{usage[:prompt_tokens]}→#{usage[:completion_tokens]} tokens (#{usage[:total_tokens]} total)"
      end
      perf = LLM::UsageStats.performance_parts(@last_stats[:performance])
      parts << perf.join(", ") unless perf.empty?
      items << { field: "Last request", value: parts.join(", ") }
    else
      items << { field: "Last request", value: "no successful requests yet" }
    end
    items
  end

  # The system prompt is NOT saved: it is derived harness state, rebuilt each
  # run from base file + harness.md.
  # `chain: false` leaves the message array out. A caller that writes only the
  # RECORD half (system.json, job.json) then neither serialises the part of the
  # save that is the chain nor reads a chain a live worker is appending to -
  # the threading rule of doc/session_layers_design.md, and what lets the run's
  # save heartbeat write the system half mid-turn (issue #725).
  def to_h(file_list, chain: true)
    record = {
      version:       1,
      created_at:    created_at.iso8601,
      user_prompts:  @user_prompts,
      last_stats:    @last_stats,
      FILE_CACHE_KEY => @file_cache.to_h,
      workdir:       file_list.workdir,
      # Sections are disjoint so restore re-adds each grant exactly once.
      access:        {
        both:  file_list.accessible_paths[:both],
        read:  file_list.accessible_paths[:read],
        write: file_list.accessible_paths[:write],
        delete: file_list.accessible_paths[:delete]
      }
    }
    record[:messages] = @messages[1..] if chain
    record
  end

  # The chain is rebuilt from the system message THIS session was constructed
  # with (current build_system_prompt), so a resumed run follows the rules as
  # they are now.
  def restore(data, file_list)
    # A half saved before per-job created_at has none; parsing nil would crash
    # the whole resume for the cost of one cosmetic /session line.
    created = data[:created_at]
    @created_at = created ? Time.parse(created) : Time.now
    @user_prompts  = data[:user_prompts] || 0
    @last_stats    = data[:last_stats]
    conversation   = data[:messages] || []
    # A legacy file stored the prompt twice (a system_prompt key AND a leading
    # system message); drop that stored message so the built prompt wins.
    conversation   = conversation.drop(1) if data.key?(:system_prompt) &&
                                             conversation.first&.fetch(:role, nil) == "system"
    @messages      = [system_message] + conversation
    @notes         = [] # saved notes are already in the chain
    @file_cache.restore(data[FILE_CACHE_KEY] || data[:FILE_CACHE_KEY] || {})

    restore_access_grants(data, file_list)
    self
  end

  # Older files used flat "files"/"dirs"/"trees" lists (read AND write). A
  # record naming NONE of them describes no access at all, and the caller's
  # list is then left alone: a job's own file carries no grants (system.json
  # does), so clearing on one would take the run's standing grant with it.
  def restore_access_grants(data, file_list)
    return unless describes_access?(data)

    file_list.clear

    access = data[:access] || data["access"]
    if access.is_a?(Hash)
      { both: :rw, read: :r, write: :w, delete: :d }.each do |section_key, mode|
        section = access[section_key] || {}
        (section[:files] || []).each { |f| file_list.add_file(f, mode) }
        (section[:dirs]  || []).each { |d| file_list.add_dir(d, mode) }
        (section[:flat_dirs] || []).each { |d| file_list.add_flat_dir(d, mode) }
      end
      return
    end

    (data[:files] || []).each { |f| file_list.add_file(f) }
    (data[:dirs]  || []).each { |d| file_list.add_dir(d) }
    (data[:trees] || []).each { |t| file_list.add_tree(t) }
  end

  private

  # True when the record names the access it grants: the modern :access hash,
  # or one of the flat lists an older file used.
  def describes_access?(data)
    data.key?("access") || %i[access files dirs trees].any? { |k| data.key?(k) }
  end

  # Where the result of +call_id+ belongs: just after the tool messages that
  # already answer the batch that asked it, so results stay in call order. The
  # LAST batch asking that id, since an earlier one may have used the same id.
  def result_slot(call_id)
    asked = @messages.rindex do |msg|
      next false unless msg[:role] == "assistant"

      Array(msg[:tool_calls]).any? { |call| call[:id] == call_id }
    end
    return @messages.size if asked.nil?

    slot = asked + 1
    slot += 1 while @messages[slot] && @messages[slot][:role] == "tool"
    slot
  end

  def system_message
    { role: "system", content: @system_prompt }
  end
end
