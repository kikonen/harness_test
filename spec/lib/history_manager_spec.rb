# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'reline'
require 'turn_engine' # for TurnEngine::HARNESS_DIR (previously relied on load order)
require 'history_manager'

# issue #119: command history is per session - each session id gets its own
# history file (.harness/sessions/<session-id>/harness_history) so entries
# from different sessions are never mixed, and concurrent runs in the same
# workdir can no longer overwrite each other's shared history file.
#
# issue #280: the id arrives as a CONSTRUCTOR parameter. The old mid-run
# re-bind (#bind_session) is gone - a mid-run /resume builds a NEW manager
# under the resumed id, exactly like startup does.
RSpec.describe HistoryManager do
  let(:workdir) { Dir.mktmpdir('history-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  let(:sid_a) { 'aaaaaaaa-bbbb-cccc-dddd-111111111111' }
  let(:sid_b) { 'ffffffff-0000-1111-2222-333333333333' }

  # Reline::HISTORY is GLOBAL to the process - clear it in each test so no
  # example depends on (or leaks) the previous example's entries.
  before { Reline::HISTORY.clear }

  let(:logger) { instance_double('Logger', error: nil) }

  def manager(session_id = nil)
    described_class.new(workdir, session_id: session_id, logger:)
  end

  def history_entries
    Reline::HISTORY.map(&:to_s)
  end

  def session_file(sid)
    File.join(workdir, '.harness', 'sessions', sid, 'harness_history')
  end

  describe 'naming the file under the session id (issues #119 / #280)' do
    it 'derives the per-session history file from the id at construction' do
      expect(manager(sid_a).history_file).to eq(session_file(sid_a))
    end

    it 'uses the legacy shared file when no session id is given' do
      expect(manager.history_file).to eq(
        File.join(workdir, '.harness', 'harness_history')
      )
    end

    it 'a resumed run gets its OWN manager under the resumed id' do
      first = manager(sid_a)
      resumed = manager(sid_b)

      expect(resumed).not_to equal(first)
      expect(resumed.history_file).to eq(session_file(sid_b))
      # The manager of the replaced run keeps pointing at its own session.
      expect(first.history_file).to eq(session_file(sid_a))
    end
  end

  describe '#load / #save round trip' do
    it 'saves to and loads from the session file only' do
      m = manager(sid_a)

      Reline::HISTORY << 'prompt one'
      Reline::HISTORY << 'line1\nline2' # multiline survives the round trip
      m.save

      expect(File.file?(session_file(sid_a))).to be true

      # A different session must NOT see sid_a's entries.
      other = manager(sid_b)
      Reline::HISTORY.clear
      other.load
      expect(history_entries).to be_empty

      # ...but sid_a loads its own entries back, including the multiline one.
      m.load
      expect(history_entries).to eq(['prompt one', "line1\nline2"])
    end

    it 'does not write to the legacy shared file when a session is named' do
      m = manager(sid_a)

      Reline::HISTORY << 'prompt'
      m.save

      legacy = File.join(workdir, '.harness', 'harness_history')
      expect(File.exist?(legacy)).to be false
    end

    it 'falls back to the legacy shared file for a session without its own' do
      legacy = File.join(workdir, '.harness', 'harness_history')
      FileUtils.mkdir_p(File.dirname(legacy))
      File.write(legacy, "old prompt\n")

      m = manager(sid_a) # sid_a has no file of its own yet
      m.load
      expect(history_entries).to eq(['old prompt'])
    end
  end

  # issue #135's symptom was a dummy dir for a throwaway id. Issue #276 made
  # it structurally impossible: the CLI resolves the resumed id BEFORE
  # constructing anything, so the manager names sid_a once and sid_b - the id
  # the run never used - is never named at all.
  describe 'resume keeps history in the RESUMED session (issues #135 / #276)' do
    before do
      # Session A persisted a few entries. A fresh process RESUMES A: the id is
      # resolved first (SessionLocator) and the manager is named once.
      seed = manager(sid_a)
      Reline::HISTORY.clear
      Reline::HISTORY << 'first prompt'
      Reline::HISTORY << 'second prompt'
      seed.save
      expect(File.file?(session_file(sid_a))).to be true

      @m = manager(sid_a) # the id this run owns - no fresh id in between
      Reline::HISTORY.clear
      @m.load # <- A's entries are now in the buffer for the resumed run
      expect(history_entries).to eq(['first prompt', 'second prompt'])
    end

    it 'saves new typed entries into the RESUMED session dir (sid_a)' do
      Reline::HISTORY << 'a fresh prompt in the resumed run'

      @m.save

      # No dummy file under an id this run never used (issue #135).
      expect(File.exist?(session_file(sid_b))).to be false
      expect(File.read(session_file(sid_a)))
        .to include('first prompt', 'second prompt', 'a fresh prompt in the resumed run')
    end

    it 'does not touch sid_a file when only loaded entries are present' do
      before_content = File.read(session_file(sid_a))

      expect { @m.save }.not_to raise_error
      expect(File.exist?(session_file(sid_b))).to be false # no dummy dir either
      expect(File.read(session_file(sid_a))).to eq(before_content)
    end
  end

  describe '#load robustness' do
    it 'starts fresh when the history file is missing' do
      expect { manager(sid_a).load }.not_to raise_error
      expect(history_entries).to be_empty
    end

    it 'skips blank lines' do
      FileUtils.mkdir_p(File.dirname(session_file(sid_a)))
      File.write(session_file(sid_a), "a\n\nb\n")

      manager(sid_a).load
      expect(history_entries).to eq(%w[a b])
    end
  end

  # issue #827: under ACP $stdout IS the protocol's wire, and #load runs before
  # the connection exists - a printed failure lands AHEAD of the first reply.
  # A directory where the history file is read is the repro: File.exist? says
  # yes, File.foreach raises EISDIR.
  describe 'a failed load or save (#827)' do
    it 'reports it to the logger and writes nothing to stdout' do
      FileUtils.mkdir_p(session_file(sid_a))

      expect { manager(sid_a).load }.not_to output.to_stdout
      expect(logger).to have_received(:error).with(/history load failed/)
    end

    it 'reports a failed save to the logger and writes nothing to stdout' do
      m = manager(sid_a)
      Reline::HISTORY << 'prompt'
      FileUtils.mkdir_p(session_file(sid_a))

      expect { m.save }.not_to output.to_stdout
      expect(logger).to have_received(:error).with(/history save failed/)
    end
  end
  # issue #188: #save decides "should I write?" with the same test the CLI
  # needs for "did this run change anything worth a saved session?". The CLI
  # must read it BEFORE #save (which clears it), hence a public query.
  describe '#has_pending_entries? (issue #188)' do
    it 'is true when the buffer holds an entry this session has not persisted' do
      m = manager(sid_a)
      Reline::HISTORY << '/model qwen'

      expect(m.has_pending_entries?).to be(true)
    end

    it 'is false for a fresh session with an empty buffer' do
      expect(manager(sid_a).has_pending_entries?).to be(false)
    end

    it 'is false once those entries have been saved' do
      m = manager(sid_a)
      Reline::HISTORY << '/model qwen'
      m.save

      expect(m.has_pending_entries?).to be(false)
    end

    it 'is false when the buffer only holds entries already persisted' do
      seed = manager(sid_a)
      Reline::HISTORY << 'persisted'
      seed.save

      later = manager(sid_a)
      Reline::HISTORY.clear
      later.load # 'persisted' is back in the buffer, but already on disk
      expect(later.has_pending_entries?).to be(false)
    end
  end
end
