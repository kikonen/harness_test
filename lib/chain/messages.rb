# frozen_string_literal: true

module Chain
  # The working chain: the message list a conversation IS, and the only place it is
  # written. Every append the harness makes is a named appender here, so no caller
  # reaches into the array and mutates it (#801), and every entry is FROZEN on the way
  # in, so a reader cannot corrupt the chain through the array it is handed (#802).
  #
  # An entry is a Chain::Message (#803), one of the five shapes in the sibling files;
  # what an entry IS is named there instead of living in whoever wrote the last
  # reader.
  #
  # #to_a hands out the Messages. The HASHES - the LLM request body and the saved
  # messages.json - come from #to_h_array at the boundary, so the wire shape stays the
  # backends' business and the saved file does not move.
  class Messages
    include Enumerable

    # The first entry, always: the system prompt, re-read live from harness.md.
    attr_reader :system_prompt

    def initialize(system_prompt:, messages: nil)
      @system_prompt = system_prompt
      @messages      = coerce_all(messages || [system_message])
    end

    # A frozen view of this chain: the same entries in the same order. The array is
    # immutable already, so this SHARES it rather than copying - a read-only caller
    # (the ACP replay, the safety check, the compactor) can be handed one and cannot
    # reach the conversation even by accident: writing to it raises.
    def snapshot
      Messages.new(system_prompt: @system_prompt, messages: @messages).freeze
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

    # THE array of entries, for the readers of the conversation. FROZEN: a reader that
    # appends or edits raises instead of silently damaging it.
    def to_a
      @messages
    end

    # The same entries as HASHES: what messages.json holds and what the LLM request
    # body is built from. The chain stores Messages, so the conversion happens HERE,
    # at the boundary - the backends keep seeing the plain shape they always did.
    def to_h_array
      @messages.map(&:to_h)
    end

    # A chain holding nothing but its system message.
    def empty?
      @messages.size == 1
    end

    # True when the chain ends on an unfinished turn: an unanswered user message, a
    # tool result with no follow-up, or an assistant with tool_calls that never
    # produced results.
    def pending?
      case (last = @messages.last)
      when User, ToolResult then true
      when ToolCall then last.tool_calls.any?
      else false
      end
    end

    # -- appends: one per thing the harness adds ------------------------------
    # Every one funnels through the single private #append, so an entry enters the
    # chain exactly one way, built by the shape that owns it.

    def user(content)
      append(User.new(content:))
    end

    def assistant(content)
      append(Assistant.new(content:))
    end

    # A tool-call turn: +message+ is the entry its owner built - a
    # Chain::ToolCall, or a hash coerced into one. tool_calls stay verbatim
    # so a killed mid-turn run keeps the round it made.
    def assistant_turn(message)
      append(message)
    end

    # A tool result: +message+ is the entry ToolCallRunner built, images and all.
    def tool_result(message)
      append(message)
    end

    def system_note(text)
      append(System.new(content: "Note: #{text}"))
    end

    # -- rewrites: an entry is REPLACED, never edited --------------------------

    # Compaction, restore and clear all land here. The entries arrive from OUTSIDE -
    # parsed JSON on restore, a rebuilt window from Session#compact - so a Hash is
    # coerced into a Message on the way in, and the array is swapped for a frozen one:
    # an object holding this Chain never goes stale, and one holding the old array
    # keeps a view that cannot drift underneath it.
    def replace_with(messages)
      @messages = coerce_all(messages)
      self
    end

    # A committed chain is text state: no base64 belongs in it or in a session file.
    # The model has seen the images by now, so the payload goes - by REPLACING the
    # entry, since an entry is frozen.
    def strip_images
      replace_with(@messages.map(&:without_images))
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
      index = @messages.rindex { |msg| msg.tool_calls&.any? }
      return [] if index.nil?

      answered = @messages[(index + 1)..].each_with_object({}) do |msg, ids|
        ids[msg.tool_call_id] = true if msg.is_a?(ToolResult)
      end
      Array(@messages[index].tool_calls).reject { |call| answered.key?(call[:id]) }
    end

    # Close the calls an interrupted round left open, so the chain that is sent carries
    # a result for every call it asks about. A result is inserted BESIDE its own call,
    # not appended: a chain the user has already moved on from (a prompt after an abort)
    # would otherwise carry a tool message after a user message, the shape the server
    # rejects anyway.
    #
    # +notes+ names what the model is told about each kind of open call and +started+
    # the ids the tool runner actually began (#813): a call it began is the one that
    # ran, and an EMPTY record means nothing says which ran (a restore, a hard kill),
    # so no call may be called "not run". Returns how many calls were closed.
    def close_unanswered_calls(notes:, started: nil)
      open = unanswered_tool_calls
      return 0 if open.empty?

      entries = @messages[0..]
      open.each do |call|
        note    = note_for(call, notes, started)
        result  = ToolResult.new(tool_call_id: call[:id], content: note)
        entries.insert(result_slot(entries, call[:id]), result)
      end
      replace_with(entries)
      open.size
    end

    # The chain's system entry. Always the first message; Session rebuilds a chain
    # around it on restore.
    def system_message
      System.new(content: @system_prompt)
    end

    private

    # THE one place an entry enters the chain.
    def append(message)
      @messages = (@messages + [Message.coerce(message)]).freeze
      self
    end

    def coerce_all(messages)
      messages.map { |message| Message.coerce(message) }.freeze
    end

    # Where the result of +call_id+ belongs: just after the tool messages that already
    # answer the batch that asked it, so results stay in call order. The LAST batch
    # asking that id, since an earlier one may have used the same id. +messages+ is the
    # array being built, so a result placed for one call is seen when the next is.
    def result_slot(messages, call_id)
      asked = messages.rindex do |msg|
        next false unless msg.tool_calls

        msg.tool_calls.any? { |call| call[:id] == call_id }
      end
      return messages.size if asked.nil?

      slot = asked + 1
      slot += 1 while messages[slot] && messages[slot].is_a?(ToolResult)
      slot
    end

    # Which note an open call takes (#813): the runner's record names the call it
    # began and never got a result for, so that one ran and - in a batch it began -
    # the others never reached a tool. With no record at all, nothing may be
    # claimed either way.
    def note_for(call, notes, started)
      return notes[:unknown] unless started&.any?
      return notes[:ran] if started.include?(call[:id])

      notes[:skipped]
    end
  end
end
