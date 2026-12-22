# frozen_string_literal: true

require_relative "../command"

module Commands
  # /dialog - bring the waiting dialog to the user.
  #
  # The dialog is a MODE of the main loop: its state is loop state, so output
  # scrolling the header away never loses the ask. Bare, this re-prints the
  # header of the dialog being served and lists the ones waiting behind it,
  # which is how the status line's action-needed marker is answered. "next" and
  # "prev" WALK the queue instead - the dialog on screen goes to the back and
  # the next one takes it - so the order never shifts under the user the way a
  # number would. Either way it asks the loop for the EDITOR on the next tick,
  # so the dialog is the line the user types into rather than a frame the
  # foreground scrolls.
  class DialogCommand < Command
    # The words the queue is walked by. A number was the first answer to "which
    # one", but it re-numbered the whole queue every time it was used (#778).
    STEPS = { "next" => 1, "n" => 1, "prev" => -1, "p" => -1 }.freeze

    HELP = CommandHelp.new(
      usage: "dialog [next|prev]",
      summary: "Show the dialog waiting for your answer and take the line to " \
        "answer it, or walk to the next or previous one held behind it",
      group: :general,
      see_also: %w[help jobs])

    def handle(args)
      word = args.to_s.strip.downcase
      return walk(word) unless word.empty?
      return main_loop.redraw_dialog if main_loop&.dialog_waiting?

      emit_role(:note, "no dialog is open")
    end

    private

    # A word names a direction through the queue; anything else says so rather
    # than doing nothing.
    def walk(word)
      step = STEPS[word]
      return emit_role(:note, "/dialog takes 'next' or 'prev'") unless step

      return if main_loop&.rotate_dialog(step)

      emit_role(:note, "no other dialog is waiting")
    end
  end
end
