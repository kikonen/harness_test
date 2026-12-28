# frozen_string_literal: true

require 'spec_helper'
require 'logger'
require 'fileutils'
require 'tmpdir'
require 'session_saver'
require 'session'
require 'session_file_cache'
require 'session_locator'
require 'file_list'
require 'system_settings'
require 'model_config'
require 'param_overrides'
require 'atomic_write'

# WHERE a job's chain reaches disk (#588): SessionSaver owns the two job
# files, the interval gates that de-dup the boundary saves, and the #822
# lock. The manager's save verbs delegate here; these drive the saver
# directly, one example group per issue the writer answers for.
RSpec.describe SessionSaver do
  # A run id of its own: SESSION_ID in session_manager_spec.rb is a top-level
  # constant, and two spec files may not name the same constant twice.
  let(:sid) { 'c0ffee00-1111-4222-8333-444455556666' }
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:logger) { Logger.new(File::NULL) }

  # One saver over an isolated workdir: the locator's session dir lives under
  # the tmp dir, so a save never touches the real project state.
  # +param_overrides+ is the zero-arg callable the contract asks for: the
  # manager resolves its shared ParamOverrides at save time, so the saver
  # must not hold the instance.
  def tmp_saver(auto_save: true, job_id: 0)
    Dir.mktmpdir do |dir|
      locator      = SessionLocator.new(dir, session_id: sid)
      file_list    = FileList.new([], workdir: dir, logger:)
      model_config = ModelConfig.new({ num_ctx: 65_536 })
      saver        = described_class.new(
        session:,
        file_list:,
        locator:,
        settings: SystemSettings.from_options({ num_ctx: 65_536, auto_save: }),
        model_config:,
        param_overrides: -> { ParamOverrides.new(model_config, profile: -> { nil }) },
        logger:
      )
      saver.job_id = job_id
      yield saver, locator, dir
    end
  end

  describe 'auto-save at prompt boundaries (issue #107)' do
    it 'does not save when auto_save is disabled' do
      tmp_saver(auto_save: false) do |saver, _locator, _dir|
        session.add_user('hello')
        expect(saver).not_to receive(:save_job_session)
        saver.maybe_auto_save('test')
      end
    end

    it 'does not save when the session is still empty' do
      tmp_saver do |saver, _locator, _dir|
        expect(saver).not_to receive(:save_job_session)
        saver.maybe_auto_save('test')
      end
    end

    it 'persists the session when auto_save is on and there is content' do
      tmp_saver do |saver, locator, _dir|
        session.add_user('hello')
        path = locator.job_session_file_path(saver.job_id)
        FileUtils.rm_f(path)

        expect(saver).to receive(:save_job_session).and_call_original
        expect { saver.maybe_auto_save('test') }
          .to change { File.file?(path) }.from(false).to(true)
      end
    end

    it 'de-duplicates saves within AUTOSAVE_MIN_INTERVAL' do
      tmp_saver do |saver, _locator, _dir|
        session.add_user('hello')
        expect(saver).to receive(:save_job_session).once.and_call_original
        saver.maybe_auto_save('first')
        saver.maybe_auto_save('second')
      end
    end

    it 'warns and continues when the save fails' do
      tmp_saver do |saver, _locator, _dir|
        session.add_user('hello')
        allow(saver).to receive(:save_job_session)
          .and_raise(Errno::EACCES, 'read-only file system')
        expect { saver.maybe_auto_save('test') }.not_to raise_error
      end
    end
  end

  # A job saves to its OWN jobs/<id>/ dir (so a sub-agent harness no longer
  # writes into the foreground dir), and a per-job save keys on the RUN id.
  describe 'per-job session save (issue #548 increment 4b)' do
    it 'writes the job OWN dir when job_id is not the foreground' do
      tmp_saver(job_id: 1) do |saver, locator, _dir|
        session.add_user('sub-agent work')

        saver.save_job_session

        meta = locator.job_session_file_path(1)
        expect(File.file?(meta)).to be(true)
        # #650: the chain is its own file beside the metadata; session.json
        # holds none of it.
        chain = locator.job_messages_file_path(1)
        expect(File.file?(chain)).to be(true)
        expect(JSON.parse(File.read(chain), symbolize_names: true)
          .map { |m| m[:content] }).to include('sub-agent work')
        data = JSON.parse(File.read(meta), symbolize_names: true)
        expect(data).not_to have_key(:messages)
      end
    end

    it 'save_job_session writes under the locator session id' do
      tmp_saver(job_id: 2) do |saver, locator, _dir|
        session.add_user('chain')

        saver.save_job_session

        path = locator.job_session_file_path(2)
        expect(File.file?(path)).to be(true)
      end
    end
  end

  # issue #766: the heartbeat asks every interval, so a save that finds the
  # files already on disk must WRITE NOTHING and answer false - the callers
  # log a save only on a real write. The comparison is with DISK bytes, so a
  # file deleted or edited behind the run's back is rewritten by the next save.
  describe 'an unchanged save writes nothing (issue #766)' do
    # Job 77 is nobody else's id: the save must never collide with a live job.
    def job_files(locator)
      [locator.job_messages_file_path(77), locator.job_session_file_path(77)]
    end

    it 'a first save writes both files and answers true' do
      tmp_saver(job_id: 77) do |saver, locator, _dir|
        session.add_user('hello')

        expect(saver.save_job_session).to be(true)
        job_files(locator).each { |path| expect(File.file?(path)).to be(true) }
      end
    end

    it 'a second identical save answers false and rewrites nothing' do
      tmp_saver(job_id: 77) do |saver, locator, _dir|
        session.add_user('hello')
        saver.save_job_session
        before = job_files(locator).to_h { |path| [path, File.binread(path)] }

        expect(saver.save_job_session).to be(false)
        job_files(locator).each do |path|
          expect(File.binread(path)).to eq(before[path])
        end
      end
    end

    it 'a save after the chain changed answers true and writes the new chain' do
      tmp_saver(job_id: 77) do |saver, locator, _dir|
        session.add_user('hello')
        saver.save_job_session

        session.add_user('more work')

        expect(saver.save_job_session).to be(true)
        chain = JSON.parse(File.read(job_files(locator).first), symbolize_names: true)
        expect(chain.map { |m| m[:content] }).to include('more work')
      end
    end

    # A chain with non-ASCII content (accents, arrows, emoji - routine in tool
    # output and model answers) is what the byte comparison must not get wrong:
    # binread is ASCII-8BIT and == against a UTF-8 string is false for
    # non-ASCII content even when the bytes on disk are identical.
    it 'dedupes non-ASCII content (byte comparison, not cross-encoding)' do
      tmp_saver(job_id: 77) do |saver, _locator, _dir|
        session.add_user('résumé → ready ✓')

        expect(saver.save_job_session).to be(true)
        expect(saver.save_job_session).to be(false)
      end
    end

    it 'rewrites a file deleted behind the run (disk, not an in-memory digest)' do
      tmp_saver(job_id: 77) do |saver, locator, _dir|
        session.add_user('hello')
        saver.save_job_session
        FileUtils.rm_f(job_files(locator).first)

        expect(saver.save_job_session).to be(true)
        expect(File.file?(job_files(locator).first)).to be(true)
      end
    end
  end

  # issue #881/#886: a save writes through AtomicWrite, the one way this
  # harness puts a record on disk. File.write truncates first and every
  # reader parses whatever exists, so a kill mid-write used to leave a
  # PARTIAL messages.json that raised on resume. The mechanism's own claims
  # are atomic_write_spec.rb's; this is the saver's half of the contract - it
  # hands the writer both job targets, the payload and its own logger. The
  # logger is asserted because AtomicWrite's fallback is the only place it is
  # used: pass none and a refused rename goes out silently.
  describe 'the save writes through AtomicWrite (issue #881)' do
    it 'gives the atomic writer both job files and its own logger' do
      tmp_saver(job_id: 78) do |saver, locator, _dir|
        session.add_user('hello')
        chain = locator.job_messages_file_path(78)
        meta  = locator.job_session_file_path(78)

        expect(AtomicWrite).to receive(:write)
          .with(chain, a_kind_of(String), logger:).and_call_original
        expect(AtomicWrite).to receive(:write)
          .with(meta, a_kind_of(String), logger:).and_call_original

        saver.save_job_session

        expect(JSON.parse(File.read(chain))).to be_an(Array)
      end
    end
  end

  # issue #822: the same two job files can be written by TWO threads - the
  # run owner's save (SystemSaver#save_run, Job#save_finished_chain, exit,
  # /save) and the job's own worker (:save ask, auto-save) - and the
  # turn_live? guard between them is a sample, not a claim. The per-job save
  # lock makes each save's read+write ONE critical section, so the writers
  # can neither tear a file nor land a stale snapshot after a newer one.
  describe 'the save lock serializes the two writers (issue #822)' do
    # Both halves of a save are instrumented - the chain read (to_h) and the
    # file write (write_own_job_session) - and nothing real is written. The
    # recorded order pins that ONE thread's read+write completes before the
    # other's begins: the whole save is the critical section, not just the
    # write (a lock only around the write would still let a stale snapshot
    # land last).
    it "one thread's read+write completes before the other's begins" do
      tmp_saver do |saver, _locator, _dir|
        order = []
        allow(session).to receive(:to_h) do |*|
          order << [Thread.current[:tag], :read]
          sleep 0.05
          order << [Thread.current[:tag], :read_done]
          {}
        end
        allow(saver).to receive(:write_own_job_session) do |_chain_h|
          order << [Thread.current[:tag], :write]
          sleep 0.05
          order << [Thread.current[:tag], :write_done]
          true
        end

        first = Thread.new do
          Thread.current[:tag] = :first
          saver.save_job_session
        end
        sleep 0.01
        second = Thread.new do
          Thread.current[:tag] = :second
          saver.save_job_session
        end
        first.join
        second.join

        expect(order).to eq(
          [[:first, :read], [:first, :read_done], [:first, :write], [:first, :write_done],
           [:second, :read], [:second, :read_done], [:second, :write], [:second, :write_done]]
        )
      end
    end
  end
end
