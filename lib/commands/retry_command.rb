# frozen_string_literal: true

require_relative "../command"

module Commands
  # /retry - re-send the session message chain (after a failed request).
  #
  # issue #235: the re-send is an LLM round (spinner, tool loop, dialogs),
  # so it MUST run on a worker thread like any other prompt - the shared
  # #submit_turn route puts the round on the run loop's worker, where the
  # loop's drain state renders its console I/O (issue #40). Running it
  # synchronously on the main thread broke that rule: no spinner was driven
  # and any dialog blocked the console, so the log moved but the console
  # looked stuck.
  class RetryCommand < Command
    HELP = CommandHelp.new(
      usage: "retry",
      summary: "Re-send the message chain after a failed request. Tool work " \
        "already done is kept, so the turn resumes from exactly there",
      group: :session,
      see_also: %w[conversation session saving])

    # Drives an LLM round: #submit_turn is only legal from the idle state.
    # While a turn is live it is refused until it becomes a :retry block event
    # to the live worker (issue #286 increment 4).
    def self.mid_turn_safe? = false

    def handle(_args)
      harness = foreground_harness
      # Nothing to replay is not a turn error: it is the answer to the request,
      # so the command states it as its own note. Starting a round only
      # to have it raise made a plain "/retry" read as a crash, and announced a
      # "Re-sending the message chain" spinner for a round that replays nothing
      # (issue #286).
      unless harness.session.pending?
        return emit_role(
          :note,
          "nothing to retry - the session ends on an answered reply " \
            "(send a prompt first)")
      end

      submit_turn(
        kind: :retry,
        job_id: registry.foreground_job.id,
        block: -> { harness.session_manager.retry })
    end
  end
end
