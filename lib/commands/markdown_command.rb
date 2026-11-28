# frozen_string_literal: true

require_relative "../command"

module Commands
  # /markdown - toggle markdown rendering of the assistant's answer (issue #106).
  # An OUTPUT posture (like the palette, not like stream/plan): it decides how the
  # answer is rendered, not how the model behaves, so it carries no spinner badge.
  # The switch lands on the NEXT answer: the loop resolves its renderer per
  # render, so the answer already being streamed keeps the old posture.
  class MarkdownCommand < Command
    HELP = CommandHelp.new(
      usage: "markdown [on|off|status]",
      summary: "Toggle markdown rendering of the assistant's answer - headings, " \
        "bold/italic, code and tables get ANSI styling (saved with the session)",
      group: :output,
      forms: ["markdown", "markdown on", "markdown off", "markdown status"],
      see_also: %w[palette],
      form_notes: {
        "markdown" => "toggle markdown rendering (on/off)",
        "markdown on" => "set it explicitly",
        "markdown off" => "set it explicitly",
        "markdown status" => "show the current posture"
      })

    def handle(args)
      case args.to_s.strip.downcase
      when "status"
        report
      when "on"
        @settings.markdown = true
        report
      when "off"
        @settings.markdown = false
        report
      when "", "toggle"
        @settings.toggle_markdown
        report
      else
        render_usage
      end
    end

    private

    def report
      if @settings.markdown?
        emit_role(:ack, "markdown: ON")
        paras = [
          "The assistant's answer is rendered as markdown: " \
            "headings, bold/italic, inline code and tables get ANSI styling."
        ]
      else
        emit_role(:ack, "markdown: OFF")
        paras = [
          "The assistant's answer is shown verbatim (raw markdown)."
        ]
      end
      # The whole report body is contiguous prose -> ONE note call, one paragraph
      # per array entry. No aligned-column block here to keep verbatim.
      paras += [
        "Colors are seeded from the output palette; palette " \
          "'none' (--no-color) renders plain text with no ANSI.",
        width_basis_line,
        "Effective from the next answer (one already being streamed keeps " \
          "the old posture).",
        "Saved with the session (resume keeps it).",
        "Startup choice: --markdown or 'markdown:' in the config."
      ]
      emit_role(:note, paras)
    end

    # The table-width basis line: an explicit column count when configured, else
    # the renderer's default (80% of the terminal). Content only - the :note role
    # adds the indent.
    def width_basis_line
      width = @settings&.markdown_max_width
      return "Table width basis: 80% of the terminal width " \
        "(set it with --markdown-width N or 'markdown_max_width:')." if width.nil?

      "Table width basis: #{width} columns " \
        "(--markdown-width / 'markdown_max_width:')."
    end
  end
end
