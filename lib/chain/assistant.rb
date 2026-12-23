# frozen_string_literal: true

require_relative "message"

module Chain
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
end
