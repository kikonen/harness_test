# frozen_string_literal: true

require_relative "../tool"
require_relative "../memories"

# Searches the project's stored memories by substring (issue #863). The store's
# cap is configurable, so a project can outgrow the "small enough to read in one
# glance" premise memory.list rests on - and the design doc's own answer to that
# was a real search. Matches names AND bodies, case-insensitively, with NO
# ranking: every match is returned, the model reads what it finds, the rule
# plan.search already sets.
module Tools
  class MemorySearchTool < Tool
    def initialize(memories, logger:)
      @memories = memories
      super(
        name: "memory.search",
        description: "Searches this project's stored memories by a query " \
          "(case-insensitive substring over memory names and note bodies). " \
          "Returns the matching memories' index lines (name + description). " \
          "Reach for it instead of memory.list once the store is too long to " \
          "read in one glance. Read a match with memory.read(name).",
        parameters: {
          type: "object",
          properties: {
            query: {
              type: "string",
              description: "Substring to match against memory names and bodies"
            }
          },
          required: ["query"],
        },
        logger:)
    end

    def execute(args)
      query = args["query"].to_s.strip
      if query.empty?
        status(:fail, "empty query")
        return "error: memory.search needs a non-empty query " \
          "(memory.list shows every memory)"
      end

      matches = @memories.search(query)
      if matches.empty?
        status(:info, "no memories match #{query.inspect}")
        return "no memories match #{query.inspect} (#{@memories.count} stored)"
      end

      status(:info, "#{matches.size} memory match(es) for #{query.inspect}")
      lines = matches.map { |m| "#{m.name} - #{m.description}" }
      "Memories matching #{query.inspect} (#{matches.size}), read one with " \
        "memory.read:\n#{lines.join("\n")}"
    end
  end
end
