# frozen_string_literal: true

require_relative "message"

module Chain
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
end
