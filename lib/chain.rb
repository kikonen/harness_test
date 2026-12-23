# frozen_string_literal: true

# The working chain: the message list a conversation IS, and the only place it is
# written. Every append the harness makes is a named appender here, so no caller
# reaches into the array and mutates it (issue #801).
#
# The entries stay plain role/content hashes: naming their shape is #803, and freezing
# them so a reader cannot corrupt the chain is #802. Until then #to_a hands out the live
# array, and the consumers that need an array-shaped chain - the LLM request, the
# compactor, the safety check, the ACP replay - use it.
class Chain
  include Enumerable

  # The first entry, always: the system prompt, re-read live from harness.md.
  attr_reader :system_prompt

  def initialize(system_prompt:, messages: nil)
    @system_prompt = system_prompt
    @messages      = messages || [system_message]
  end

  # A frozen COPY: the same entries in the same order, in an array of its own. The
  # array is copied but the entries are SHARED, so this costs one pointer per message
  # and nothing more. A read-only caller - the ACP replay, the safety check, the
  # compactor - can be handed one and cannot reach the conversation even by accident:
  # appending raises rather than damaging the chain. Freezing the ENTRIES themselves
  # is #802; until then a shared entry is still editable.
  def snapshot
    Chain.new(system_prompt: @system_prompt, messages: @messages.dup.freeze).freeze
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

  # THE array, for the consumers that need the chain array-shaped. Read-only by
  # convention - making a reader unable to corrupt it is #802.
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

  # -- rewrites: the chain is replaced whole, never edited in place ----------

  # Compaction, restore and clear all land here: the caller builds the new chain and
  # the array is REPLACED in place, so an object holding this Chain never goes stale.
  def replace_with(messages)
    @messages.replace(messages)
    self
  end

  # A committed chain is text state: no base64 belongs in it or in a session file.
  def strip_images
    @messages.each { |m| m.delete(:images) }
    self
  end

  # harness.md is re-read live; the first chain message must follow it.
  def update_system_prompt(text)
    @system_prompt = text
    @messages[0][:content] = text
    self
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

    open.each do |call|
      result = { role: "tool", tool_call_id: call[:id], content: note }
      @messages.insert(result_slot(call[:id]), result)
    end
    open.size
  end

  # The chain's system entry. Always the first message; Session rebuilds a chain
  # around it on restore.
  def system_message
    { role: "system", content: @system_prompt }
  end

  private

  # THE one place an entry enters the chain.
  def append(message)
    @messages << message
    self
  end

  # Where the result of +call_id+ belongs: just after the tool messages that already
  # answer the batch that asked it, so results stay in call order. The LAST batch
  # asking that id, since an earlier one may have used the same id.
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
end
