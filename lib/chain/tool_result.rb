# frozen_string_literal: true

require_relative "message"

module Chain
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
