# frozen_string_literal: true

require_relative "../command"
require_relative "../memories"
require_relative "store_listing"

module Commands
  # /memory - list the project's memories, print one note's body, or search the
  # store for a word.
  #
  # The same data the model sees through memory.list / memory.read /
  # memory.search. Memories is a stateless reader over the on-disk dir, so this
  # command builds its own instance from the run's workdir and both sides read the
  # SAME dir - the dir is the single source of truth, so they cannot drift (#286:
  # it reaches the FS directly, not through Harness). Issue #10.
  #
  # The listing is a :table with its own number column and an entry opens by name
  # or by that number (#474, increment 20); the row/selector/rule shape is shared
  # with /plans through StoreListing. The MODEL SIDE is unchanged: a tool result is
  # :text and is never rendered, so the ordinal there would be a position the model
  # could misread - the number is the owner-side listing's.
  class MemoryCommand < Command
    include StoreListing

    HELP = CommandHelp.new(
      usage: "memory [name|N|query]",
      forms: ["memory", "memory <name>", "memory <N>", "memory <query>"],
      summary: "List the project's memories (#{Memories::DIR}/), print one " \
        "note's body by name or by its number, or search names and bodies",
      group: :session,
      see_also: %w[skills session])

    def handle(args)
      name = args.to_s.strip

      return list_memories if name.empty?

      show_memory(name)
    end

    private

    def memories
      Memories.new(@locator.workdir, max_memories: @settings && @settings.max_memories)
    end

    def list_memories
      all = memories.all
      if all.empty?
        # The empty-state guidance is contiguous prose -> ONE note call.
        emit_role(
          :note,
          [
            "No memories stored (#{memories.dir}).",
            "The model saves one with memory.add(name:, text:); " \
              "the file is #{Memories::DIR}/<name>.md."
          ])
        return
      end

      emit_list(
        title: "Memories (#{all.size}/#{memories.max_memories} notes, " \
          "#{Memories::MAX_BODY_CHARS} chars max each):",
        kind: :table,
        columns: %i[number name description chars],
        items: listing_rows(all),
        footer: ["Show one with: /memory <name>  or  /memory <N>"],
        origin: "memory")
    end

    def show_memory(requested)
      all = memories.all
      index = list_index(requested, all.size)

      if index
        entry = all[index]
        return show_body(
          store_rule(Memories::DIR, entry.name, index),
          memories.body(entry.name))
      end

      name = memories.normalize_name(requested)
      body = name.nil? ? nil : memories.body(name)
      return show_body(store_rule(Memories::DIR, name, nil), body) if body

      # A word that names no note is a QUERY, not a wrong name (#863): at the size
      # this store reaches, "no memory named X" sends the owner back to a listing
      # too long to read. What the word was NOT is still reported when nothing
      # matches it either.
      matches = memories.search(requested)
      return show_matches(requested, matches, all) unless matches.empty?

      explain_unnamed(requested, name)
    end

    def show_matches(requested, matches, all)
      hits = matches.map(&:name)
      emit_list(
        title: "No memory named #{requested.inspect} - #{hits.size} note(s) " \
          "mention it:",
        kind: :table,
        columns: %i[number name description chars],
        # The numbers stay the LISTING's (#474): numbered by their place among the
        # matches, they would open a different note than /memory <N> reads.
        items: listing_rows(all).select { |row| hits.include?(row[:name]) },
        footer: ["Show one with: /memory <name>  or  /memory <N>"],
        origin: "memory")
    end

    def explain_unnamed(requested, name)
      message =
        if name.nil?
          "a memory name is one path segment, or a memory number: #{requested}"
        else
          "no memory named '#{name}' (#{available_hint})"
        end

      emit_status(label: "memory", verdict: :fail, message:)
    end

    def available_hint
      names = memories.names
      names.empty? ? "no memories stored" : names.join(", ")
    end
  end
end
