# frozen_string_literal: true

require_relative "../tool"
require "time"

module Tools

  class GetTimeTool < Tool
    def initialize(logger:)
      super(
        name: "time.now",
        description: "Returns the current date and time in ISO 8601 format.",
        parameters: {
          type: "object",
          properties: {},
          required: []
        },
        logger:)
    end

    def execute(_args)
      Time.now.iso8601
    end
  end
end
