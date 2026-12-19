# frozen_string_literal: true

require_relative "../command"

module Commands
  # /dialog - re-print the open dialog's header.
  #
  # The dialog is a MODE of the main loop: its state is loop state, so output
  # scrolling the header away never loses the ask. This brings the header back
  # (and lists the dialogs held behind it); the answer is still typed into the
  # loop's one input path - nothing here answers anything.
  class DialogCommand < Command
    HELP = CommandHelp.new(
      usage: "dialog",
      summary: "Re-print the open dialog's header while it waits for your " \
        "answer (the dialog stays open)",
      group: :general,
      see_also: %w[help])

    def handle(_args)
      return main_loop.redraw_dialog if main_loop&.dialog_waiting?

      emit_role(:note, "no dialog is open")
    end
  end
end
