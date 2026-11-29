# frozen_string_literal: true

require_relative "tool"

# The mid-turn note and save-request mailbox (issue #582), extracted from
# Harness so the turn, SessionManager and the worker all talk to this object
# instead of reaching into the harness. WORKER-OWNED state (issue #286): every
# write is a worker dispatch (:note), every read is worker code (the turn loop,
# Worker#follow_up_late_note), every discard is a worker round (SessionManager
# #answer_prompt runs inside a worker round). The main thread reaches a mailbox
# only through a queued event, so there is no cross-thread touch and no mutex:
# a lock here would be evidence of a design the loop is meant to make impossible.
class TurnMailbox
  # The console line naming WHY a mid-turn note could not be applied (:late -
  # the answer was already being written; :leftover - the turn that received it
  # died before any request could take it).
  NOTE_DISCARD_MESSAGES = {
    late: "arrived too late to steer this answer - it was NOT sent to the model. " \
      "Send it again if you still mean it.",
    leftover: "was left over from your previous turn and never reached the model - " \
      "it is NOT applied. Send it again if you still mean it."
  }.freeze

  def initialize(logger)
    @logger         = logger
    @user_note      = nil
    @save_requested = false
    @late_notes     = []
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

  # Consume the in-flight note (the latest line won; nil when there is none).
  def take_user_note
    note = @user_note
    @user_note = nil
    note
  end

  # Only one note is in flight: the latest line wins.
  def user_note_text=(text)
    note = text.to_s.strip
    @user_note = note.empty? ? nil : note
  end

  # A note that arrived while the request that produced the final answer was
  # already in flight cannot steer that answer. It is NOT consumed and NOT
  # lost: it is flagged so the round's end can hand it to
  # Worker#follow_up_late_note, which sends it as a follow-up prompt. Returns
  # the note, nil when none is in flight.
  def mark_pending_user_note
    return nil if @user_note.nil?

    @late_notes << @user_note
    @user_note
  end

  # The notes flagged during this turn, oldest first (consumed once).
  def take_late_notes
    notes = @late_notes
    @late_notes = []
    notes
  end

  # A note still pending when a turn ends is dropped here, not injected into
  # the next prompt as a phantom mid-turn note - only a finished turn can tell
  # a late note from a usable one.
  def discard_pending_user_note(kind)
    note = take_user_note
    return nil if note.nil?

    @logger.warn "user mid-turn note discarded (#{kind}): #{note}"
    Tool.push_status(
      label: "note",
      verdict: :warn,
      # It must also name WHICH note, or the user can't tell which line to resend.
      message: "#{NOTE_DISCARD_MESSAGES.fetch(kind)} The note was: #{note}")
    note
  end
end
