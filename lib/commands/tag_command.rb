# frozen_string_literal: true

require_relative "../command"
require_relative "../session_locator"

module Commands
  # /tag - show, set or clear this session's short label (issue #670).
  #
  #   /tag               show the current tag (or that none is set)
  #   /tag <label>       set it (unique in the working directory)
  #   /tag default       clear it
  #
  # The tag is a human-readable alias for the session: it is shown beside the id
  # in /sessions, the startup banner, /about and /session, and accepted by
  # --resume in place of the long id. It lives in the run's SessionLocator and is
  # written into the saved record on the next save, so a resume restores it - the
  # same "saved with the session" rule as the model profile and the postures.
  class TagCommand < Command
    HELP = CommandHelp.new(
      usage: "tag [label|default]",
      summary: "Show, set or clear this session's short unique label " \
        "(letters, digits, '-' and '_'; usable with --resume <tag>)",
      group: :session,
      forms: [
        "tag",
        "tag <label>",
        "tag default"
      ],
      see_also: %w[session sessions save],
      form_notes: {
        "tag" => "show the current tag",
        "tag <label>" => "set a unique label (letters, digits, '-', '_')",
        "tag default" => "clear the tag"
      })

    def handle(args)
      words = args.to_s.strip.split(/\s+/).reject(&:empty?)

      case words.size
      when 0 then show
      when 1 then assign_or_clear(words[0])
      else render_usage
      end
    end

    private

    def show
      tag = @locator.tag
      if tag.nil? || tag.empty?
        emit_role(
          :note,
          "No tag set. Set one with /tag <label> (short, unique in this " \
            "directory; then resume with bin/harness --resume <label>).")
      else
        emit_role(:note, "This session's tag: #{tag}")
      end
    end

    def assign_or_clear(word)
      if %w[default clear].include?(word.downcase)
        clear_tag
        return
      end

      apply_tag(word)
    end

    def clear_tag
      if @locator.tag.nil? || @locator.tag.to_s.empty?
        emit_role(:note, "No tag set.")
        return
      end

      old = @locator.tag
      @locator.tag = nil
      emit_role(:note, "Tag cleared (was #{old}).")
    end

    def apply_tag(label)
      unless @locator.valid_tag?(label)
        emit_role(
          :note,
          "Invalid tag #{label.inspect}. Use 1-32 characters: letters, digits, " \
            "'-' or '_', starting with a letter or digit.")
        return
      end

      if @locator.tag_taken?(label, except_id: @locator.session_id)
        emit_role(
          :note,
          "Tag #{label.inspect} is already used by another saved session in " \
            "this directory. Choose another (/sessions lists them).")
        return
      end

      @locator.tag = label
      emit_role(
        :note,
        "Tag set to #{label}. It is saved with the session; resume this run " \
          "later with: bin/harness --resume #{label}")
    end
  end
end
