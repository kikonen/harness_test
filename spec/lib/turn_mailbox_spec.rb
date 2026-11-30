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

  # The mailbox holds NO note: the job's event queue is the submit's only home.
  # What the mailbox does is name the leftover case for the user.
  describe 'a leftover submit' do
    it 'reports the discarded submit with the note it was' do
      box = mailbox
      expect(box.report_discarded_note('too late')).to eq('too late')
    end

    it 'says the note never reached the model and must be resent' do
      expect(TurnMailbox::NOTE_DISCARD_MESSAGE)
        .to include('never reached the model')
        .and include('NOT applied')
        .and include('Send it again')
    end

    it 'reports nothing when there is no leftover' do
      expect(mailbox.report_discarded_note(nil)).to be_nil
    end

    it 'holds no note of its own' do
      expect(mailbox).not_to respond_to(:user_note_text=)
      expect(mailbox).not_to respond_to(:take_user_note)
    end
  end
end
