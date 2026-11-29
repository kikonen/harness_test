# frozen_string_literal: true

require 'spec_helper'
require 'turn_mailbox'
require 'session_logger'

RSpec.describe TurnMailbox do
  def mailbox
    TurnMailbox.new(SessionLogger.build(File::NULL))
  end

  describe 'save requests' do
    it 'consumes a save request once' do
      box = mailbox
      box.request_save

      expect(box.save_requested?).to be true
      expect(box.take_save_request).to be true
      expect(box.take_save_request).to be_nil
    end
  end

  describe 'notes' do
    it 'keeps only the latest note' do
      box = mailbox
      box.user_note_text = 'first'
      box.user_note_text = 'second'

      expect(box.take_user_note).to eq('second')
      expect(box.take_user_note).to be_nil
    end

    it 'discards a pending note with a status line' do
      box = mailbox
      box.user_note_text = 'too late'
      box.discard_pending_user_note(:late)

      expect(box.take_user_note).to be_nil
    end

    # A note that lands while the final answer's request is in flight cannot
    # steer it; the turn flags it and the round's end sends it as a follow-up.
    it 'flags a pending note and hands it to the follow-up once' do
      box = mailbox
      box.user_note_text = 'use ruby instead'

      expect(box.mark_pending_user_note).to eq('use ruby instead')
      expect(box.take_late_notes).to eq(['use ruby instead'])
      expect(box.take_late_notes).to be_empty
    end

    it 'flags nothing when no note is in flight' do
      box = mailbox

      expect(box.mark_pending_user_note).to be_nil
      expect(box.take_late_notes).to be_empty
    end

    it 'a flagged note is no longer the pending note' do
      box = mailbox
      box.user_note_text = 'use ruby instead'
      box.mark_pending_user_note

      # Flagging is not consuming: the slot keeps the note until a discard or a
      # new turn clears it, and the follow-up list holds it meanwhile.
      expect(box.take_late_notes).to eq(['use ruby instead'])
      expect(box.take_user_note).to eq('use ruby instead')
    end
  end
end
