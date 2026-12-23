# frozen_string_literal: true

# The working chain: the message list a conversation IS, and the only place it is
# written. Every append the harness makes is a named appender here, so no caller
# reaches into the array and mutates it (#801), and every entry is FROZEN on the way
# in, so a reader cannot corrupt the chain through the array it is handed (#802).
#
# An entry is a Chain::Message (#803): one frozen value object per shape, so what an
# entry IS is named here instead of living in whoever wrote the last reader. A key
# the chain does not carry is a NoMethodError at the call rather than a nil three
# files later, and an entry built wrong raises where it is BUILT.
#
# #to_a hands out the Messages. The HASHES - the LLM request body and the saved
# messages.json - come from #to_h_array at the boundary, so the wire shape stays the
# backends' business and the saved file does not move.
class Chain
  include Enumerable

  # -- the entries ----------------------------------------------------------

  # One entry of the conversation. Five shapes, one class each, and each one owns
  # its role, checks what it is given, and knows the key order it is saved in.
  #
  # +content+ is optional everywhere: an assistant tool-call turn carries none, and
  # a saved entry from an older harness may have none at all. What is NOT optional
  # is the shape - a tool result must name the call it answers, and an entry may
  # not carry another role's key.
  class Message
    # Every key an entry may carry. A key from an older save that no builder writes
    # any more is kept in #extras and re-emitted, so resuming an old session cannot
    # silently drop part of its conversation.
    KEYS = %i[role content tool_calls tool_call_id images reasoning].freeze

    NO_EXTRAS = {}.freeze

    attr_reader :role, :extras

    class << self
      # A parsed entry - messages.json, or a file an older harness wrote - becomes a
      # Message HERE, which is where a malformed one raises instead of turning into
      # a nil at some reader three files later.
      def from_h(hash)
        klass = class_for(hash[:role], hash[:tool_calls])
        own   = klass::FIELDS
        clash = (hash.keys - own - [:role]) & (KEYS - [:role])
        unless clash.empty?
          raise ArgumentError, "a #{klass::ROLE} chain entry carries #{clash.join(', ')}"
        end

        klass.new(**hash.slice(*own), extras: hash.except(:role, *own))
      end

      # What the chain stores: a Message, or a Hash coerced into one. Frozen either
      # way - the entry is immutable, which is what makes #to_a safe to hand out.
      def coerce(message)
        (message.is_a?(Message) ? message : from_h(message)).freeze
      end

      private

      def class_for(role, tool_calls)
        case role
        when "system"    then System
        when "user"      then User
        when "assistant" then tool_calls.nil? ? Assistant : ToolCall
        when "tool"      then ToolResult
        else raise ArgumentError, "chain entry with an unknown role: #{role.inspect}"
        end
      end
    end

    def initialize(role, extras)
      @role   = role
      @extras = deep_freeze(extras)
    end

    def ==(other)
      other.class == self.class && other.to_h == to_h
    end
    alias eql? ==

    # Every entry answers all five, so a reader that does not know the shape still
    # cannot get a nil by misspelling a key - it asks for a method instead.
    def content      = nil
    def tool_calls   = nil
    def tool_call_id = nil
    def images       = nil
    def reasoning    = nil

    # A committed chain is text state: the images the model has already seen go.
    def without_images
      self
    end

    private

    # Freeze a payload all the way DOWN: a mutable :tool_calls array inside a frozen
    # message would still be a way for a reader to edit the conversation (#802).
    def deep_freeze(value)
      case value
      when Hash then value.each_value { |v| deep_freeze(v) }.freeze
      when Array then value.each { |v| deep_freeze(v) }.freeze
      when String then value.freeze
      else value
      end
    end

    # A system prompt, or the note the harness adds beside one.
    class System < Message
      ROLE   = "system"
      FIELDS = %i[content].freeze

      attr_reader :content

      def initialize(content: nil, extras: NO_EXTRAS)
        super(ROLE, extras)
        @content = content
      end

      def to_h
        { role:, content: }.merge(extras)
      end
    end

    class User < Message
      ROLE   = "user"
      FIELDS = %i[content].freeze

      attr_reader :content

      def initialize(content: nil, extras: NO_EXTRAS)
        super(ROLE, extras)
        @content = content
      end

      def to_h
        { role:, content: }.merge(extras)
      end
    end

    # A final answer: it carries no calls, so the turn it belongs to is over.
    class Assistant < Message
      ROLE   = "assistant"
      FIELDS = %i[content reasoning].freeze

      attr_reader :content, :reasoning

      def initialize(content: nil, reasoning: nil, extras: NO_EXTRAS)
        super(ROLE, extras)
        @content   = content
        @reasoning = reasoning
      end

      def to_h
        entry = { role:, content: }
        entry[:reasoning] = reasoning if reasoning
        entry.merge(extras)
      end
    end

    # An assistant turn carrying tool calls: their results are not beside it yet.
    # tool_calls stay verbatim, so a killed mid-turn run keeps the round it made.
    class ToolCall < Message
      ROLE   = "assistant"
      FIELDS = %i[content tool_calls reasoning].freeze

      attr_reader :content, :tool_calls, :reasoning

      def initialize(content: nil, tool_calls:, reasoning: nil, extras: NO_EXTRAS)
        raise ArgumentError, "a tool-call turn needs its tool_calls" if tool_calls.nil?

        super(ROLE, extras)
        @content    = content
        @tool_calls = deep_freeze(tool_calls)
        @reasoning  = reasoning
      end

      def to_h
        entry = { role:, content:, tool_calls: }
        entry[:reasoning] = reasoning if reasoning
        entry.merge(extras)
      end
    end

    # A tool result: the answer to ONE call, identified by its id.
    class ToolResult < Message
      ROLE   = "tool"
      FIELDS = %i[tool_call_id content images].freeze

      attr_reader :tool_call_id, :content, :images

      def initialize(tool_call_id:, content: nil, images: nil, extras: NO_EXTRAS)
        if tool_call_id.nil? || tool_call_id.to_s.empty?
          raise ArgumentError, "a tool result needs the id of the call it answers"
        end

        super(ROLE, extras)
        @tool_call_id = tool_call_id
        @content      = content
        @images       = deep_freeze(images)
      end

      def to_h
        entry = { role:, tool_call_id:, content: }
        entry[:images] = images if images&.any?
        entry.merge(extras)
      end

      def without_images
        self.class.new(tool_call_id:, content:, extras:)
      end
    end
  end

  # -- the chain ------------------------------------------------------------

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
    when Message::User, Message::ToolResult then true
    when Message::ToolCall then last.tool_calls.any?
    else false
    end
  end

  # -- appends: one per thing the harness adds ------------------------------
  # Every one funnels through the single private #append, so an entry enters the
  # chain exactly one way, built by the shape that owns it.

  def user(content)
    append(Message::User.new(content:))
  end

  def assistant(content)
    append(Message::Assistant.new(content:))
  end

  # A tool-call turn: +message+ is the entry its owner built - a
  # Chain::Message::ToolCall, or a hash coerced into one. tool_calls stay verbatim
  # so a killed mid-turn run keeps the round it made.
  def assistant_turn(message)
    append(message)
  end

  # A tool result: +message+ is the entry ToolCallRunner built, images and all.
  def tool_result(message)
    append(message)
  end

  def system_note(text)
    append(Message::System.new(content: "Note: #{text}"))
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
      ids[msg.tool_call_id] = true if msg.is_a?(Message::ToolResult)
    end
    Array(@messages[index].tool_calls).reject { |call| answered.key?(call[:id]) }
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
      result = Message::ToolResult.new(tool_call_id: call[:id], content: note)
      entries.insert(result_slot(entries, call[:id]), result)
    end
    replace_with(entries)
    open.size
  end

  # The chain's system entry. Always the first message; Session rebuilds a chain
  # around it on restore.
  def system_message
    Message::System.new(content: @system_prompt)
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
    slot += 1 while messages[slot] && messages[slot].is_a?(Message::ToolResult)
    slot
  end
end
