# frozen_string_literal: true

require_relative "tool"

# The save-request flag (issue #582), worker-owned state (issue #286): the main
# thread flips it through Job#request_save and the job's own thread consumes it
# in TurnRunner.
#
# A STEERING SUBMIT IS NOT HELD HERE. The job's event queue is its only home:
# the worker parks it when a round is live and the live turn claims it at its
# own request boundary. A second container for the same submit is what made one
# submit into two things (doc/worker_design.md).
class TurnMailbox
  # The console line naming WHY a steering submit was not applied: the turn that
  # received it ended before any request could take it.
  NOTE_DISCARD_MESSAGE = "was left over from your previous turn and never reached " \
    "the model - it is NOT applied. Send it again if you still mean it."

  def initialize(logger)
    @logger         = logger
    @save_requested = false
  end

  def request_save
    @save_requested = true
  end

  def save_requested?
    @save_requested == true
  end

  # Consume the save request (nil when there is none).
  def take_save_request
    return nil unless @save_requested

    @save_requested = false
    true
  end

  # Report a steering submit the previous turn left unclaimed. The submit is
  # already off the queue (Job#take_held_notes took it); this only states the
  # case, so the user knows which line to resend.
  def report_discarded_note(note)
    return nil if note.nil?

    @logger.warn "user mid-turn note discarded (leftover): #{note}"
    Tool.push_status(
      label: "note",
      verdict: :warn,
      # It must also name WHICH note, or the user can't tell which line to resend.
      message: "#{NOTE_DISCARD_MESSAGE} The note was: #{note}")
    note
  end
end
