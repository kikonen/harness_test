# frozen_string_literal: true

require 'spec_helper'
require 'job_registry'
require 'system_record'
require 'session_locator'
require 'session'
require 'system_settings'
require 'worker'

# SystemRecord is the system-owned half of a save (doc/session_layers_design.md):
# the run owner's SystemSaver builds it with the JobRegistry it DESCRIBES and the
# SystemSettings it writes, so a per-TurnEngine SessionManager never reaches a
# scheduling registry or the run's config. The layered WRITE shapes are asserted
# here; the whole-run save is system_saver_spec.rb's.
RSpec.describe SystemRecord do
  let(:settings) { SystemSettings.from_options({}) }
  let(:logger) { Logger.new(File::NULL) }

  def registry_with_tail(tail)
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main)
    registry.foreground_buffer.restore(tail)
    registry
  end

  it 'reports the foreground job id the registry holds at read time' do
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main)
    node = registry.add_job(kind: :command, requested_by: registry.jobs.first)
    registry.foreground = node.id

    expect(described_class.new(registry, settings:, logger:).foreground_job).to eq(node.id)
  end

  # The keys are read live, not snapshotted when SystemRecord is built: a system adds
  # jobs and switches the foreground after CLI#setup, and the save must record
  # the registry as it is at save time.
  it 'reads the registry live, not a snapshot taken at construction' do
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main)
    record = described_class.new(registry, settings:, logger:)

    expect(record.foreground_job).to eq(0)

    node = registry.add_job(kind: :command, requested_by: registry.jobs.first)
    registry.foreground = node.id

    expect(record.foreground_job).to eq(node.id)
  end

  it 'supplies the foreground buffer replay tail (the JobRegistry save shape)' do
    tail = [{ type: 'user', origin: 'user', content: 'do the thing' }]
    registry = registry_with_tail(tail)

    expect(described_class.new(registry, settings:, logger:).replay_tail).to eq(
      registry.replay_tail_for_save
    )
  end

  it 'returns an empty tail when the disabled window records nothing' do
    registry = JobRegistry.new(max_saved: 0, logger: Logger.new(File::NULL))
    registry.add_job(kind: :main)

    expect(described_class.new(registry, settings:, logger:).replay_tail).to eq([])
  end
  # issue #548 increment 2: the writer persists the system -> job map and the next
  # job id. next_id is read live so a resumed system continues numbering.
  it 'reports next_id so a resumed system never reuses a job id' do
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main)
    registry.add_job(kind: :command)

    expect(described_class.new(registry, settings:, logger:).next_id).to eq(2)
  end

  # The system.json index is enumeration + size metadata only (issue #548 E): it
  # names each job (id/kind/status/dir/messages) and does NOT duplicate the per-job
  # detail (result, requested_by, dependencies) - those live only in job.json.
  it 'records the index as id/kind/status/dir/messages, with no per-job detail' do
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    main = registry.add_job(kind: :main)
    registry.add_job(kind: :command, requested_by: main, dependencies: [main])

    jobs = described_class.new(registry, settings:, logger:).jobs_for_save

    expect(jobs.map { |j| j[:id] }).to eq([0, 1])
    expect(jobs[0][:kind]).to eq(:main)
    expect(jobs[1][:dir]).to eq('jobs/1')
    expect(jobs[1]).not_to have_key(:requested_by)
    expect(jobs[1]).not_to have_key(:dependencies)
    expect(jobs[1]).not_to have_key(:result)
  end

  # The index's message count is a chain read. A worker with a round running is
  # appending to that array, so main records nil for that job rather than count
  # a chain mid-mutation. A PARKED worker mutates nothing and is counted (a
  # resumed job has one, and its size must still be recorded).
  it 'reports no conversation size for a job whose worker has a live round' do
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    main = registry.add_job(kind: :main)
    busy   = registry.add_job(kind: :sub_agent, requested_by: main)
    parked = registry.add_job(kind: :sub_agent, requested_by: main)
    # attach_turn_engine wires the manager to the job, so the stand-in answers one.
    manager = Object.new
    manager.define_singleton_method(:owner_job=) { |_job| nil }
    [busy, parked].each do |job|
      job.attach_turn_engine(Object.new.tap do |h|
        h.define_singleton_method(:session) do
          Session.new('sys', file_cache: SessionFileCache.new)
        end
        h.define_singleton_method(:session_manager) { manager }
      end)
    end
    parked_worker = Worker.new(registry: registry, job: parked, logger: Logger.new(File::NULL)).start
    busy_worker   = Worker.new(registry: registry, job: busy, logger: Logger.new(File::NULL)).start
    busy_worker.submit_block(kind: :compact, block: -> { sleep 2 })
    sleep 0.4

    begin
      index = described_class.new(registry, settings:, logger:).jobs_for_save
      expect(index.map { |j| j[:messages] }).to eq([0, nil, 0])
    ensure
      busy_worker.stop
      parked_worker&.stop
    end
  end
  # Edges are ids, not live Job refs, and they live in the job's own record. A
  # dependency that is a callable predicate (not a Job) has no id to record; it is
  # omitted (its re-resolution belongs to increment 4).
  it 'records job edges as ids in job.json, omitting a non-Job dependency' do
    Dir.mktmpdir do |dir|
      id      = 'edededed-0000-0000-0000-000000000000'
      locator = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      registry.add_job(kind: :command, requested_by: main, dependencies: [main])
      registry.add_job(kind: :timed, dependencies: [-> { true }])

      described_class.new(registry, settings:, logger:).write_system_files(
        locator, session_h(id, dir))

      command = locator.read_job_record(1)
      expect(command[:requested_by]).to eq(main.id)   # id, not a Job object
      expect(command[:dependencies]).to eq([main.id]) # ids, not Job objects
      expect(locator.read_job_record(2)[:dependencies]).to eq([])
    end
  end

  # issue #670: the run's locator tag is written into system.json (read off the
  # locator like the id), and a later locator resolves the session by that tag.
  it 'writes the locator tag into system.json so it resolves on resume' do
    Dir.mktmpdir do |dir|
      id       = 't1t1t1t1-0000-0000-0000-000000000000'
      locator  = SessionLocator.new(dir, session_id: id)
      locator.tag = 'auth-refactor'
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      # A realistic access shape (nested per-tier hashes), so SessionLocator#list
      # can count grants instead of dropping the entry on a malformed record.
      sh = {
        version: 1, session_id: id,
        created_at: '2026-01-01T00:00:00+00:00', workdir: dir,
        Session::FILE_CACHE_KEY => {},
        access: { both: { files: [], dirs: [], flat_dirs: [] } }
      }

      described_class.new(registry, settings:, logger:).write_system_files(locator, sh)

      run = JSON.parse(File.read(locator.system_file_path), symbolize_names: true)
      expect(run[:tag]).to eq('auth-refactor')

      # A fresh locator over the same workdir resolves the session by tag and
      # reports the tag in its listing.
      reader = SessionLocator.new(dir)
      expect(reader.find_id!('auth-refactor')).to eq(id)
      expect(reader.list.find { |s| s[:id] == id }[:tag]).to eq('auth-refactor')
    end
  end

  # The run's save heartbeat calls this every beat (issue #725). With dedupe: true
  # a beat whose system.json would come out byte-identical to the one this record
  # last wrote skips the WHOLE write, so a quiet minute costs no disk. The flag is
  # opt-in: the exit save and /save always write.
  it 'skips the whole write with dedupe on when the record has not changed' do
    Dir.mktmpdir do |dir|
      id      = 'f7f7f7f7-0000-0000-0000-000000000000'
      locator = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main   = registry.add_job(kind: :main)
      record = described_class.new(registry, settings:, logger:)

      expect(record.write_system_files(locator, session_h(id, dir), dedupe: true)).not_to be_nil
      # Nothing changed and the file was replaced by hand: a skipped write leaves
      # the replacement in place, which is the proof no write happened.
      File.write(locator.system_file_path, 'hand-written')
      expect(record.write_system_files(locator, session_h(id, dir), dedupe: true)).to be_nil
      expect(File.read(locator.system_file_path)).to eq('hand-written')

      # A job added since that beat changes the index, so the beat writes.
      registry.add_job(kind: :command, requested_by: main)
      expect(record.write_system_files(locator, session_h(id, dir), dedupe: true)).not_to be_nil
      expect(File.read(locator.system_file_path)).not_to eq('hand-written')

      # Without the flag the very same record is written again (exit save, /save).
      expect(record.write_system_files(locator, session_h(id, dir))).not_to be_nil
      expect(File.read(locator.system_file_path)).not_to eq('hand-written')
    end
  end

  def session_h(id, workdir)
    {
      version: 1,
      session_id: id,
      created_at: '2026-01-01T00:00:00+00:00',
      workdir:,
      Session::FILE_CACHE_KEY => {},
      access: { both: [], read: [], write: [], delete: [] }
    }
  end

  # issue #886: every file this record writes goes through AtomicWrite, so a kill
  # cannot leave a PARTIAL one behind. A truncated system.json is the worst case of
  # the three: it raises on resume AND makes the session vanish from /sessions in
  # silence, because #list and #search both rescue the entry away and compact it.
  # A truncated job.json / replay.json raises on resume. The mechanism itself is
  # atomic_write_spec.rb's; this is the record half's claim - all three files, and
  # the logger the fallback would warn on.
  it 'writes system.json, job.json and replay.json through the atomic writer' do
    Dir.mktmpdir do |dir|
      id       = 'f1f1f1f1-0000-0000-0000-000000000000'
      locator  = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job = registry.add_job(kind: :main)

      allow(AtomicWrite).to receive(:write).and_call_original

      described_class.new(registry, settings:, logger:).write_system_files(
        locator, session_h(id, dir))

      expect(AtomicWrite).to have_received(:write).exactly(3).times
      [locator.system_file_path, locator.job_file_path(job.id),
       locator.job_replay_file_path(job.id)].each do |target|
        expect(AtomicWrite).to have_received(:write)
          .with(target, a_kind_of(String), logger: logger)
      end
    end
  end

  # The dedupe state must not claim a payload that never fully landed. Setting
  # @last_system_payload BEFORE the writes (as it was) meant a beat that failed on
  # a job file was remembered as done, so the next identical heartbeat beat skipped
  # and those job files stayed missing.
  it 'a write that fails part-way is not remembered as done' do
    Dir.mktmpdir do |dir|
      id       = 'e2e2e2e2-0000-0000-0000-000000000000'
      locator  = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job = registry.add_job(kind: :main)
      record = described_class.new(registry, settings:, logger:)
      replay = locator.job_replay_file_path(job.id)

      allow(AtomicWrite).to receive(:write).and_call_original
      allow(AtomicWrite).to receive(:write)
        .with(replay, a_kind_of(String), logger: logger).and_raise(Errno::EACCES)

      expect { record.write_system_files(locator, session_h(id, dir), dedupe: true) }
        .to raise_error(Errno::EACCES)

      allow(AtomicWrite).to receive(:write).and_call_original
      # Same payload, next beat: it must WRITE again, not dedupe away.
      expect(record.write_system_files(locator, session_h(id, dir), dedupe: true))
        .not_to be_nil
      expect(File.file?(replay)).to be(true)
    end
  end

  it 'writes system.json + an empty replay.json for a one-job system' do
    Dir.mktmpdir do |dir|
      id       = 'aaaaaaaa-0000-0000-0000-000000000000'
      locator  = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      described_class.new(registry, settings:, logger:).write_system_files(
        locator, session_h(id, dir))

      run = JSON.parse(File.read(locator.system_file_path), symbolize_names: true)
      expect(run[:foreground_job]).to eq(0)
      expect(run[:next_id]).to eq(1)
      expect(run[:jobs].map { |j| j[:id] }).to eq([0])
      expect(run[:jobs].first[:dir]).to eq('jobs/0')
      expect(JSON.parse(File.read(locator.job_replay_file_path(0)))).to eq([])
    end
  end

  it 'records NO conversation in the system half - the seam SystemRecord enforces' do
    Dir.mktmpdir do |dir|
      id       = 'bbbbbbbb-0000-0000-0000-000000000000'
      locator  = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)
      sh       = session_h(id, dir)
      sh[:messages] = [{ role: 'user', content: 'secret chain' }]

      described_class.new(registry, settings:, logger:).write_system_files(locator, sh)

      run = JSON.parse(File.read(locator.system_file_path), symbolize_names: true)
      expect(run).not_to have_key(:messages)
    end
  end

  # issue #548 increment 4b: write_system_files writes a replay.json for EVERY
  # retained job, not just the foreground one.
  it 'writes replay.json for every retained job (not only the foreground)' do
    Dir.mktmpdir do |dir|
      id       = 'dddddddd-0000-0000-0000-000000000000'
      locator  = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: main)
      child.buffer.put(type: :response, origin: :session_manager, content: 'child shown')
      child.buffer.keep_window
      registry.foreground = main.id

      described_class.new(registry, settings:, logger:).write_system_files(
        locator, session_h(id, dir))

      fg = JSON.parse(File.read(locator.job_replay_file_path(0)), symbolize_names: true)
      job1 = JSON.parse(File.read(locator.job_replay_file_path(1)), symbolize_names: true)
      expect(fg).to eq([])
      expect(job1.first[:content]).to eq('child shown')
    end
  end

  it 'writes the system -> job map from a real registry, postures off the settings' do
    Dir.mktmpdir do |dir|
      id       = 'cccccccc-0000-0000-0000-000000000000'
      locator  = SessionLocator.new(dir, session_id: id)
      settings = SystemSettings.from_options({ yolo: true })
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      registry.add_job(kind: :command, requested_by: main, dependencies: [main])
      registry.foreground_buffer.restore([{ type: 'user', origin: 'user', content: 'shown' }])

      described_class.new(registry, settings:, logger:).write_system_files(
        locator, session_h(id, dir))

      run = JSON.parse(File.read(locator.system_file_path), symbolize_names: true)
      expect(run[:next_id]).to eq(2)
      expect(run[:jobs].map { |j| j[:id] }).to eq([0, 1])
      expect(run[:yolo]).to be(true)
      # Edges are not in the index (issue #548 E); they live in job.json.
      expect(run[:jobs][1]).not_to have_key(:requested_by)
      replay = JSON.parse(File.read(locator.job_replay_file_path(0)), symbolize_names: true)
      expect(replay.first[:content]).to eq('shown')
    end
  end

  # issue #784: the reasoning cap is saved with the session. It is a COUNT, not
  # a boolean posture, so it is written straight (nil = no cap), never through
  # the posture? reader - and a session saved before the key existed simply has
  # no key, which restore_persisted reads as "keep the config value".
  it 'saves the reasoning cap from the settings it was built with (issue #784)' do
    Dir.mktmpdir do |dir|
      id       = 'aaaaaaaa-0000-0000-0000-000000000000'
      locator  = SessionLocator.new(dir, session_id: id)
      settings = SystemSettings.from_options({ reasoning_lines: 8 })
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      described_class.new(registry, settings:, logger:).write_system_files(
        locator, session_h(id, dir))

      run = JSON.parse(File.read(locator.system_file_path), symbolize_names: true)
      expect(run[:reasoning_lines]).to eq(8)
    end
  end

  it 'saves no cap as an explicit null (issue #784)' do
    Dir.mktmpdir do |dir|
      id       = 'bbbbbbbb-0000-0000-0000-000000000000'
      locator  = SessionLocator.new(dir, session_id: id)
      settings = SystemSettings.from_options({})
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      described_class.new(registry, settings:, logger:).write_system_files(
        locator, session_h(id, dir))

      run = JSON.parse(File.read(locator.system_file_path), symbolize_names: true)
      expect(run).to have_key(:reasoning_lines)
      expect(run[:reasoning_lines]).to be_nil
    end
  end

  # issue #548 increment 1 (per-job record): every retained job gets its own
  # jobs/<id>/job.json - the detail system.json's jobs[] index points at.
  it 'writes a job.json for every retained job (the per-job record)' do
    Dir.mktmpdir do |dir|
      id      = 'eeeeeeee-0000-0000-0000-000000000000'
      locator = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main  = registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: main, dependencies: [main])
      child.finish('child answer')

      described_class.new(registry, settings:, logger:).write_system_files(
        locator, session_h(id, dir))

      job0 = locator.read_job_record(0)
      job1 = locator.read_job_record(1)
      # The round trip is JSON: a Symbol value reads back as a String.
      expect(job0).to eq(id: 0, kind: 'main', status: 'pending', result: nil,
                         requested_by: nil, launch: nil, type: nil, mission: nil,
                         dependencies: [])
      expect(job1[:kind]).to eq('sub_agent')
      expect(job1[:status]).to eq('finished')
      expect(job1[:result]).to eq('child answer')
      expect(job1[:requested_by]).to eq(main.id)
      expect(job1[:dependencies]).to eq([main.id])
      # A job record carries no run UUID: the directory name and system.json own it.
      expect(job1).not_to have_key(:session_id)
    end
  end

  # issue #286 Step B: how a job was launched (:spawn vs :explore) is a LAUNCH
  # fact, so a save writes it into job.json and a resume READS it back as a symbol
  # rather than re-deriving it from status churn.
  it 'persists the launch fact into job.json and reads it back symbolized on resume' do
    Dir.mktmpdir do |dir|
      id      = 'c0c0c0c0-0000-0000-0000-000000000000'
      locator = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main  = registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      registry.add_job(kind: :sub_agent, requested_by: main, id: child.id + 1)

      described_class.new(registry, settings:, logger:).write_system_files(locator, session_h(id, dir))

      expect(locator.read_job_record(child.id)[:launch]).to eq('spawn') # raw JSON
      expect(locator.read_job_record(child.id + 1)[:launch]).to be_nil

      # job_restores only lists a job that has a saved conversation file; seed one
      # for the child so the restore reader (what CLI#restore_jobs consumes) runs.
      File.write(locator.job_session_file_path(child.id), JSON.generate(messages: []))
      # job_restores carries the fact so CLI#restore_jobs rebuilds it.
      restored = locator.job_restores.find { |r| r[:id] == child.id }
      expect(restored[:launch]).to eq(:spawn)
    end
  end

  # The mission is a job fact like kind/launch/type: it rides job.json, so a
  # resumed run rebuilds the peer naming the ask that started it (#749).
  it 'persists the mission into job.json and reads it back through job_restores' do
    Dir.mktmpdir do |dir|
      id      = 'd4d4d4d4-0000-0000-0000-000000000000'
      locator = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main  = registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn,
                               mission: 'find the parser in lib/x.rb')

      described_class.new(registry, settings:, logger:).write_system_files(locator, session_h(id, dir))

      expect(locator.read_job_record(child.id)[:mission])
        .to eq('find the parser in lib/x.rb')
      expect(locator.read_job_record(main.id)[:mission]).to be_nil

      # job_restores only lists a job that has a saved conversation file; seed one
      # for the child so the restore reader (what CLI#restore_jobs consumes) runs.
      File.write(locator.job_session_file_path(child.id), JSON.generate(messages: []))
      restored = locator.job_restores.find { |r| r[:id] == child.id }
      expect(restored[:mission]).to eq('find the parser in lib/x.rb')
    end
  end

  # The status the save leaves behind: a :running job whose worker has no round
  # live is a claim no round backs, and the record must say so - a resume reads
  # :interrupted back as :pending, and /sessions can name why the job never
  # finished. A worker with a live round keeps :running (genuinely running).
  # (#823: the claim ends with the round that made it, so the shape that
  # reaches :interrupted is a claim with no round behind it, not an unwound
  # round - that one released its claim and saves as :pending, the spec below.)
  it 'saves a running job with no live worker round as interrupted' do
    Dir.mktmpdir do |dir|
      id      = 'g1g1g1g1-0000-0000-0000-000000000000'
      locator = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      stale  = registry.add_job(kind: :main)
      worker = Worker.new(registry: registry, job: stale, logger: Logger.new(File::NULL)).start
      stale.mark_running

      begin
        described_class.new(registry, settings:, logger:).write_system_files(locator, session_h(id, dir))
        expect(locator.read_job_record(0)[:status]).to eq('interrupted')
      ensure
        worker.stop
      end
    end
  end

  # The other half of the same record (#823): a round that ended - completed or
  # unwound mid-flight - released its claim in its own ensure, so the save
  # records the job it left behind (:pending). A resume reads :pending and
  # :interrupted back as :pending either way; retryability rides the chain.
  it 'saves a job whose round ended as pending: the claim ended with the round' do
    Dir.mktmpdir do |dir|
      id      = 'g2g2g2g2-0000-0000-0000-000000000000'
      locator = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      stale  = registry.add_job(kind: :main)
      worker = Worker.new(registry: registry, job: stale, logger: Logger.new(File::NULL)).start
      worker.submit_block(kind: :compact, block: -> { sleep 2 })
      sleep 0.4
      worker.stop

      begin
        described_class.new(registry, settings:, logger:).write_system_files(locator, session_h(id, dir))
        expect(locator.read_job_record(0)[:status]).to eq('pending')
      ensure
        worker.stop
      end
    end
  end

  # The resume half of the pile-up fix (issue #286, the e63caae8 report): a
  # job the save recorded as :finished must come back :finished - a resume
  # that flipped it to :pending made a one-off unclosable and invisible to
  # the retention cap, so resumed sub_agents piled up forever.
  it 'restores a saved finished job as finished: a resume keeps the saved status' do
    Dir.mktmpdir do |dir|
      id      = 'h1h1h1h1-0000-0000-0000-000000000000'
      locator = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main  = registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: main)
      child.finish('findings')
      described_class.new(registry, settings:, logger:).write_system_files(locator, session_h(id, dir))

      saved = JSON.parse(
        File.read(locator.job_file_path(child.id)), symbolize_names: true)
      expect(saved[:status]).to eq('finished')

      rebuilt = JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :sub_agent, id: child.id)
      rebuilt.restore_status(saved[:status])
      expect(rebuilt.status).to eq(:finished)
      expect(rebuilt.finished?).to be true
    end
  end

  it 'records a job result that is not JSON-representable as a labelled placeholder' do
    Dir.mktmpdir do |dir|
      id      = 'ffffffff-0000-0000-0000-000000000000'
      locator = SessionLocator.new(dir, session_id: id)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main).finish(->(x) { x })

      described_class.new(registry, settings:, logger:).write_system_files(
        locator, session_h(id, dir))

      expect(locator.read_job_record(0)[:result]).to eq('(unserializable Proc)')
    end
  end
end
