# frozen_string_literal: true

require_relative "../command"

module Commands
  # /about - the run's GLOBAL facts: what the harness IS, whatever the session
  # inside it holds. Issue #607 moved them off the startup banner; issue #786
  # split them from the session's OWN facts (id, tag, log file), which /session
  # shows - one command per scope, and neither repeats the other's facts.
  #
  # Every compact fact is a field/value row in ONE table (issue #786: the
  # table-like data belongs IN the table, not as full-width lines under it).
  # A fact whose value is a whole sentence stays prose (#607's measured call: a
  # sentence in a cell wraps inside the narrow value column and reads worse) -
  # the consent explanations. The input tips are the one non-scalar block: a
  # "Tips:" header and bullet points.
  class AboutCommand < Command
    HELP = CommandHelp.new(
      usage: "about",
      summary: "Show the run's global facts: model and endpoint, image " \
        "posture, palette, streaming, working directory, process id, consent " \
        "postures, MCP servers and the input tips",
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
      emit_list(
        title: "Tips:",
        kind: :bullet,
        columns: %i[value],
        items: tips.map { |tip| { value: tip } },
        origin: "about")
    end

    private

    # The compact run facts, one field/value row each, read from the run's own
    # state. A row without meaning yet is skipped (no MCP servers, no consent
    # mode). The consent rows carry the posture NAME only - the sentence that
    # explains it is prose below the table.
    def table_facts
      out = []
      out << { field: "Model", value: model_display }
      image = image_mode_display
      out << { field: "Tool-result images", value: image } if image
      out << { field: "Output palette", value: @settings.output_palette.name }
      responses = @settings.stream? ? "streamed" : "buffered"
      out << { field: "LLM responses", value: responses }
      out << { field: "Working directory", value: @locator.workdir }
      out << { field: "Process id", value: process_id_display }
      posture = @settings.command_mode_label
      out << { field: "Command consent", value: posture } if posture
      out << { field: "File consent", value: file_consent_label }
      mcp_notes.each { |note| out << { field: "MCP", value: note } }
      out
    end

    # The facts whose value is a whole sentence - too long to sit in a table
    # cell, so they stay labeled prose lines (#607).
    def prose_facts
      out = []
      posture = command_consent_display
      out << "Command consent: #{posture}" if posture
      out << "File consent: #{file_access_display}"
      out
    end

    def model_display
      manager = foreground_turn_engine.session_manager
      "#{manager.active_profile_name} " \
        "(#{manager.target_display} @ #{foreground_turn_engine.model_config.base_url})"
    end

    # The image posture is named only when servers are declared: MCP servers are
    # the only source of tool-result images, and the two cases behave differently.
    def image_mode_display
      return nil unless Array(@settings.mcp_servers).any?

      return "inlined to the model" if foreground_turn_engine.vision?

      "files only (no vision profile)"
    end

    def mcp_notes
      Array(foreground_turn_engine.mcp_status_notes)
    end

    # The pid with its kill hint (issue #527): the hint is only useful beside
    # the number, and the case it serves is a run that must be stopped from
    # outside. The banner prints the bare pid; this repeats it once the banner
    # has scrolled away.
    def process_id_display
      "#{Process.pid} (#{kill_hint})"
    end

    # Same platform split CommandRunner#kill_process_tree uses for its own children.
    def kill_hint
      Gem.win_platform? ? "taskkill /PID #{Process.pid} /T /F" : "kill #{Process.pid}"
    end

    def file_consent_label
      @settings.grant_workdir? ? "standing grant" : "per-path consent"
    end

    # The shell consent posture as a sentence, with the disaster floor named so
    # YOLO ON is never mistaken for "nothing asks". nil when no mode is resolved.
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

    # The file-consent sentence, matching the banner's wording so a run that
    # asks for no file inside the project still names what DOES ask (an
    # invisible standing grant reads as a run that protects nothing).
    def file_access_display
      unless @settings.grant_workdir?
        return "per-path consent - every file and directory asks (grant_workdir: false)"
      end

      "standing grant on #{@locator.workdir} - read, write and delete inside " \
        "the project run without asking (.git/.harness/.env* and any path outside " \
        "it still ask; /clear removes the grant, /grant shows it)"
    end

    # The four input tips the banner used to print. Detailed guidance is behind
    # /help <topic>; these are the glanceable forms. The "Tips:" header names
    # the block, so a bullet carries no "Tip: " prefix of its own.
    def tips
      [
        "type a plain message (no /) to send it directly to the model.",
        "Enter adds a newline; the submit key sends the whole buffer " \
          "(Ctrl+Enter on Windows console, Alt/AltGr+Enter on Unix). See /help input.",
        "a line starting with ! runs a shell command locally; a line " \
          "starting with / is a command.",
        "type a note while the model is working to steer it mid-turn. See /help notes."
      ]
    end
  end
end
