# frozen_string_literal: true

require_relative "../command"

module Commands
  # /dialog - bring the waiting dialog to the user.
  #
  # The dialog is a MODE of the main loop: its state is loop state, so output
  # scrolling the header away never loses the ask. With a dialog open this
  # re-prints its header and lists the ones held behind it; with nothing open it
  # serves the oldest held one, which is how the status line's action-needed
  # marker is answered. "/dialog <n>" serves the n-th waiting dialog instead.
  # Either way it asks the loop for the EDITOR on the next tick, so the dialog
  # is the line the user types into rather than a frame the foreground scrolls.
  class DialogCommand < Command
    HELP = CommandHelp.new(
      usage: "dialog [n]",
      summary: "Show the dialog waiting for your answer and take the line to " \
        "answer it, or serve the n-th one held behind it",
      group: :general,
      see_also: %w[help jobs])

    def handle(args)
      number = args.to_s.strip
      return serve_held(number) unless number.empty?
      return main_loop.redraw_dialog if main_loop&.dialog_waiting?

      emit_role(:note, "no dialog is open")
    end

    private

    # A number names a WAITING dialog (#list_deferred_dialogs prints them in
    # this order). Anything else says so rather than doing nothing.
    def serve_held(number)
      return emit_role(:note, "/dialog takes the number of a waiting dialog") \
        unless number.match?(/\A\d+\z/)
      return if main_loop&.serve_dialog(number)

      emit_role(:note, "no waiting dialog ##{number}")
    end
  end
end
