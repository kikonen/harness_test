# frozen_string_literal: true

require_relative "message"

module Chain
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
end
