# frozen_string_literal: true

require_relative "../command"

module Commands
  # /about - the run facts the startup banner no longer prints (issue #607).
  # The banner is now a one-liner; the bulk of it (session id, model, image
  # posture, consent postures, palette, streaming, MCP status, input tips) lives
  # here so it is available mid-session instead of only at startup and gone after
  # one scroll. The compact scalar facts render as a field/value table (the same
  # shape /session uses); the long explanatory lines and the tips stay prose,
  # because a whole sentence in a table cell wraps inside the narrow value column
  # and reads worse.
  class AboutCommand < Command
    HELP = CommandHelp.new(
      usage: "about",
      summary: "Show the run's facts: session id, model and endpoint, image " \
        "posture, consent postures, palette, streaming, MCP servers and the input tips",
      group: :general,
      see_also: %w[help session models palette stream mcp input notes])

    def handle(_args)
      emit_list(
        title: nil,
        kind: :table,
        columns: %i[field value],
        items: table_facts,
        origin: "about")
      prose = prose_facts
      emit_role(:note, prose) unless prose.empty?
      tips.each { |tip| emit_role(:note, tip) }
    end

    private

    # The compact run facts, one field/value row each, read from the run's own
    # state. A row is skipped only when its value has no meaning yet (no MCP
    # servers declared) or the run has no session id.
    def table_facts
      out = []
      sid = session_id
      out << { field: "Session id", value: sid } if sid
      tag = @locator&.tag
      out << { field: "Tag", value: tag } if tag && !tag.to_s.empty?
      out << { field: "Model", value: model_display }
      image = image_mode_display
      out << { field: "Tool-result images", value: image } if image
      out << { field: "Output palette", value: @settings.output_palette.name }
      responses = @settings.stream? ? "streamed" : "buffered"
      out << { field: "LLM responses", value: responses }
      out
    end

    # The facts whose value is a whole sentence - too long to sit in a table cell,
    # so they stay labeled prose lines.
    def prose_facts
      out = ["Working directory: #{@file_list.workdir}"]
      posture = command_consent_display
      out << "Command consent: #{posture}" if posture
      out << "File consent: #{file_access_display}"
      mcp_notes.each { |note| out << "MCP: #{note}" }
      out
    end

    # The run's session id, read from its locator (the startup banner prints the
    # same value; the session itself carries no id, so the locator is the source).
    def session_id
      @locator&.session_id
    end

    def model_display
      manager = foreground_harness.session_manager
      "#{manager.active_profile_name} " \
        "(#{manager.target_display} @ #{foreground_harness.model_config.base_url})"
    end

    # The image posture is named only when servers are declared: MCP servers are
    # the only source of tool-result images, and the two cases behave differently.
    def image_mode_display
      return nil unless Array(@settings.mcp_servers).any?

      return "inlined to the model" if foreground_harness.vision?

      "files only (no vision profile)"
    end

    def mcp_notes
      Array(foreground_harness.mcp_status_notes)
    end

    # The shell consent posture, with the disaster floor named so YOLO ON is never
    # mistaken for "nothing asks". nil when no mode is resolved.
    def command_consent_display
      label = @settings.command_mode_label
      return nil if label.nil?

      base =
        if @settings.yolo?
          "YOLO - unapproved commands run without asking; disaster " \
            "commands still ask"
        elsif label == "AUTO-APPROVE"
          'AUTO-APPROVE - a "safe:" model verdict runs without asking'
        else
          "MANUAL - unapproved commands ask (/yolo status shows the postures)"
        end
      return base unless @settings.denylist_safe_approve?

      "#{base}; denylist + \"safe:\" also runs without asking " \
        "(command_safety_auto_approve: denylist)"
    end

    # The file-consent line, matching the banner's wording so a run that asks for
    # no file inside the project still names what DOES ask (an invisible standing
    # grant reads as a run that protects nothing).
    def file_access_display
      unless @settings.grant_workdir?
        return "per-path consent - every file and directory asks (grant_workdir: false)"
      end

      "standing grant on #{@file_list.workdir} - read, write and delete inside " \
        "the project run without asking (.git/.harness/.env* and any path outside " \
        "it still ask; /clear removes the grant, /grant shows it)"
    end

    # The four input tips the banner used to print. Detailed guidance is behind
    # /help <topic>; these are the glanceable forms.
    def tips
      [
        "Tip: type a plain message (no /) to send it directly to the model.",
        "Tip: Enter adds a newline; the submit key sends the whole buffer " \
          "(Ctrl+Enter on Windows console, Alt/AltGr+Enter on Unix). See /help input.",
        "Tip: a line starting with ! runs a shell command locally; a line " \
          "starting with / is a command.",
        "Tip: type a note while the model is working to steer it mid-turn. " \
          "See /help notes."
      ]
    end
  end
end
