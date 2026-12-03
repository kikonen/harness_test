# frozen_string_literal: true

require_relative "../command"

module Commands
  # /about - the run facts the startup banner no longer prints (issue #607).
  # The banner is now a one-liner; the bulk of it (model, image posture, consent
  # postures, palette, streaming, MCP status, input tips) lives here so it is
  # available mid-session instead of only at startup and gone after one scroll.
  class AboutCommand < Command
    HELP = CommandHelp.new(
      usage: "about",
      summary: "Show the run's facts: model and endpoint, image posture, " \
        "consent postures, palette, streaming, MCP servers and the input tips",
      group: :general,
      see_also: %w[help session models palette stream mcp input notes])

    def handle(_args)
      items = facts
      items.each { |field, value| emit_role(:note, "#{field}: #{value}") }
      tips.each { |tip| emit_role(:note, tip) }
    end

    private

    # The facts the old banner printed, in the same order. Each is read from the
    # run's own state; nothing here invents a value the banner used to compute.
    def facts
      out = []
      out << ["Model", model_display]
      image = image_mode_display
      out << ["Tool-result images", image] if image
      out << ["Working directory", @file_list.workdir]
      posture = command_consent_display
      out << ["Command consent", posture] if posture
      out << ["File consent", file_access_display]
      out << ["Output palette", @settings.output_palette.name]
      out << ["LLM responses", @settings.stream? ? "streamed" : "buffered"]
      mcp_notes.each { |note| out << ["MCP", note] }
      out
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
