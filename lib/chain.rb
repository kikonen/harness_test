# frozen_string_literal: true

# The working chain: the message list a conversation IS, and the only place it is
# written. Every append the harness makes is a named appender here, so no caller
# reaches into the array and mutates it (#801), and every entry is FROZEN on the way
# in, so a reader cannot corrupt the chain through the array it is handed (#802).
#
# The entries stay plain role/content hashes: naming their shape is #803. The
# consumers that need the chain array-shaped - the LLM request, the compactor, the
# safety check, the ACP replay - take #to_a, which is frozen.
class Chain
  include Enumerable

  # The first entry, always: the system prompt, re-read live from harness.md.
  attr_reader :system_prompt

  def initialize(system_prompt:, messages: nil)
    @system_prompt = system_prompt
    @messages      = freeze_all(messages || [system_message])
  end

  # A frozen view of this chain: the same entries in the same order. The array is
  # immutable already, so this SHARES it rather than copying - a read-only caller
  # (the ACP replay, the safety check, the compactor) can be handed one and cannot
  # reach the conversation even by accident: writing to it raises.
  def snapshot
    Chain.new(system_prompt: @system_prompt, messages: @messages).freeze
  end

  def each(&)
    @messages.each(&)
  end

  def size
    @messages.size
  end

  def [](index)
    @messages[index]
  end

  def first
    @messages.first
  end

  def last
    @messages.last
  end

  # THE array, for the consumers that need the chain array-shaped. FROZEN: a reader
  # that appends or edits raises instead of silently damaging the conversation.
  def to_a
    @messages
  end

  # A chain holding nothing but its system message.
  def empty?
    @messages.size == 1
  end

  # True when the chain ends on an unfinished turn: an unanswered user message, a
  # tool result with no follow-up, or an assistant with tool_calls that never
  # produced results.
  def pending?
    last = @messages.last
    case last[:role]
    when "user", "tool" then true
    else last[:role] == "assistant" && Array(last[:tool_calls]).any?
    end
  end

  # -- appends: one per thing the harness adds ------------------------------
  # Every one funnels through the single private #append, so an entry enters the
  # chain exactly one way.

  def user(content)
    append({ role: "user", content: })
  end

  def assistant(content)
    append({ role: "assistant", content: })
  end

  # A tool-call turn. tool_calls stay verbatim so a killed mid-turn run keeps the
  # round it made.
  def assistant_turn(message)
    append(message)
  end

  # A tool result. ToolCallRunner builds the entry and its content may carry inline
  # images, so this appends what it is given rather than rebuilding it and risking a
  # dropped key.
  def tool_result(message)
    append(message)
  end

  def system_note(text)
    append({ role: "system", content: "Note: #{text}" })
  end

  # -- rewrites: an entry is REPLACED, never edited --------------------------

  # Compaction, restore and clear all land here. The entries arrive from OUTSIDE -
  # parsed JSON on restore, a rebuilt window from Session#compact - so they are
  # frozen on the way in, and the array is swapped for a frozen one: an object
  # holding this Chain never goes stale, and one holding the old array keeps a view
  # that cannot drift underneath it.
  def replace_with(messages)
    @messages = freeze_all(messages)
    self
  end

  # A committed chain is text state: no base64 belongs in it or in a session file.
  # The model has seen the images by now, so the payload goes - by REPLACING the
  # entry, since an entry is frozen.
  def strip_images
    stripped = @messages.map do |m|
      m.key?(:images) ? m.reject { |key, _| key == :images } : m
    end
    replace_with(stripped)
  end

  # harness.md is re-read live; the first chain message must follow it.
  def update_system_prompt(text)
    @system_prompt = text
    replace_with([system_message] + @messages[1..])
  end

  # -- the chain's own queries ----------------------------------------------

  # The tool_calls no tool result ever answered. A round appends its results as the
  # batch runs, so a round that unwound mid-batch stops with calls beside no result
  # - and a chain asking about a call with no result is one the server rejects
  # (#792).
  #
  # ONE batch is open at a time, on the LAST assistant message carrying calls: a
  # later round cannot begin without this one closed first. A result can only FOLLOW
  # its call, so only what comes after the batch can answer it - reading the whole
  # chain would let an earlier batch's result stand in for a later call that reuses
  # its id. The batch is not the chain's END either: a prompt saved before its own
  # request went out leaves it mid-chain.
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

  # Close the calls an interrupted round left open, so the chain that is sent carries
  # a result for every call it asks about. A result is inserted BESIDE its own call,
  # not appended: a chain the user has already moved on from (a prompt after an abort)
  # would otherwise carry a tool message after a user message, the shape the server
  # rejects anyway. +note+ is what the model is told about a call that never ran.
  # Returns how many calls were closed.
  def close_unanswered_calls(note:)
    open = unanswered_tool_calls
    return 0 if open.empty?

    entries = @messages[0..]
    open.each do |call|
      result = { role: "tool", tool_call_id: call[:id], content: note }
      entries.insert(result_slot(entries, call[:id]), result)
    end
    replace_with(entries)
    open.size
  end

  # The chain's system entry. Always the first message; Session rebuilds a chain
  # around it on restore.
  def system_message
    { role: "system", content: @system_prompt }
  end

  private

  # THE one place an entry enters the chain. Only the new entry is frozen and the
  # array is rebuilt: the entries already in it are frozen, so walking them again on
  # every append would be O(n) per append for nothing.
  def append(message)
    @messages = (@messages + [freeze_entry(message)]).freeze
    self
  end

  # Freeze a whole chain: every entry, then the array.
  def freeze_all(messages)
    messages.each { |m| freeze_entry(m) }
    messages.freeze
  end

  # An entry is frozen all the way DOWN: a mutable :tool_calls array inside a frozen
  # message would still be a way for a reader to edit the conversation.
  def freeze_entry(message)
    message.each_value { |value| freeze_deep(value) }
    message.freeze
  end

  def freeze_deep(value)
    case value
    when Hash then value.each_value { |v| freeze_deep(v) }.freeze
    when Array then value.each { |v| freeze_deep(v) }.freeze
    when String then value.freeze
    else value
    end
  end

  # Where the result of +call_id+ belongs: just after the tool messages that already
  # answer the batch that asked it, so results stay in call order. The LAST batch
  # asking that id, since an earlier one may have used the same id. +messages+ is the
  # array being built, so a result placed for one call is seen when the next is.
  def result_slot(messages, call_id)
    asked = messages.rindex do |msg|
      next false unless msg[:role] == "assistant"

      Array(msg[:tool_calls]).any? { |call| call[:id] == call_id }
    end
    return messages.size if asked.nil?

    slot = asked + 1
    slot += 1 while messages[slot] && messages[slot][:role] == "tool"
    slot
  end
end
