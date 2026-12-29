# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'json'
require 'job_registry'
require 'session_locator'
require 'session_manager'
require 'file_list'
require 'system_settings'
require 'system_record'
require 'system_saver'
require 'worker'

# SystemSaver is the system's owner-built half of persistence: the CLI hands it
# its own registry so a per-TurnEngine SessionManager never assembles a file it does
# not own, and the SAME object is the read side a resume restores job state
# through. The layered WRITE shapes are covered in system_record_spec.rb, the
# whole-run save in cli_spec.rb.
JOB_RUN_ID = 'a9a9a9a9-0000-0000-0000-000000000000'

RSpec.describe SystemSaver do
  let(:settings) { SystemSettings.from_options({}) }

  def turn_engine_double(settings)
    Object.new.tap do |h|
      h.define_singleton_method(:settings) { settings }
      h.define_singleton_method(:mcp_connected_summary) { [] }
    end
  end

  def session_h(id, workdir = Dir.pwd)
    {
      version: 1,
      session_id: id,
      created_at: '2026-01-01T00:00:00+00:00',
      workdir:,
      Session::FILE_CACHE_KEY => {},
      access: { both: [], read: [], write: [], delete: [] }
    }
  end

  # A locator that names the session these specs save and read under.
  def saver_for(dir, id, registry, logger:)
    SystemSaver.new(SessionLocator.new(dir, session_id: id), registry, settings:, logger:)
  end

  # A job agent bare enough to save: the real Session + SessionManager pair, which
  # is all a run-level save reads off a job's engine.
  def job_turn_engine(dir, session, manager)
    Object.new.tap do |h|
      h.define_singleton_method(:session) { session }
      h.define_singleton_method(:locator) { SessionLocator.new(dir, session_id: JOB_RUN_ID) }
      h.define_singleton_method(:file_list) { FileList.new([], workdir: dir, logger: Logger.new(File::NULL)) }
      h.define_singleton_method(:session_manager) { manager }
      h.define_singleton_method(:model_config) { ModelConfig.new({}) }
      h.define_singleton_method(:settings) { SystemSettings.from_options({}) }
      h.define_singleton_method(:mcp_connected_summary) { [] }
      h.define_singleton_method(:output_palette) { UI::Palette.fetch(nil) }
      h.define_singleton_method(:yolo?) { false }
      h.define_singleton_method(:stream?) { false }
      h.define_singleton_method(:markdown?) { false }
    end
  end

  def job_agent(dir, content)
    session = Session.new('sys', file_cache: SessionFileCache.new)
    session.add_user(content)
    file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
    manager   = SessionManager.new(job_turn_engine(dir, session, nil), file_list, logger: Logger.new(File::NULL))
    job_turn_engine(dir, session, manager)
  end

  describe 'the registry seam' do
    it 'holds the registry it was built from (the CLI reads it back)' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      expect(SystemSaver.new(SessionLocator.new('dir'), registry, settings:, logger: Logger.new(File::NULL)).registry).to be(registry)
    end

    # The saved foreground is the registry's fact, read live: #548 moved it off a
    # per-TurnEngine object onto the object that owns the registry.
    it 'reports the foreground job the registry holds at read time' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      other = registry.add_job(kind: :command, requested_by: main)
      saver = SystemSaver.new(SessionLocator.new('dir'), registry, settings:, logger: Logger.new(File::NULL))

      expect(saver.foreground_job).to eq(main.id)
      registry.foreground = other.id
      expect(saver.foreground_job).to eq(other.id)
    end
  end

  # issue #548 increment 3: the layered READ side. A save wrote one dir per job;
  # a resume reads each job's own status and shown tail back onto the job this
  # run has under that id, and names the ids it cannot.
  describe 'the layered read side (issue #548)' do
    def saved_system(dir, id, registry)
      saver_for(dir, id, registry, logger: Logger.new(File::NULL)).write_system_files(session_h(id, dir))
    end

    it "reads each job's own half back, with the system half kept separate" do
      Dir.mktmpdir do |dir|
        id = 'c0c0c0c0-0000-0000-0000-000000000000'
        locator = SessionLocator.new(dir, session_id: id)
        saved_registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main = saved_registry.add_job(kind: :main)
        main.buffer.put(type: :response, origin: 'session_manager', content: 'main shown')
        saved_registry.foreground = main.id
        saved_system(dir, id, saved_registry)
        File.write(locator.job_session_file_path(0),
                   JSON.generate({ messages: [{ role: 'user', content: 'main chain' }],
                                   active_profile_id: 'x' }))

        saver = SystemSaver.new(locator, JobRegistry.new(logger: Logger.new(File::NULL)), settings:, logger: Logger.new(File::NULL))
        # The job half comes back through job_restores; the system half stays in
        # read_system. Nothing folds one into the other (#548).
        restore = saver.job_restores.first
        expect(restore[:id]).to eq(0)
        expect(restore[:session][:messages].first[:content]).to eq('main chain')
        expect(restore[:session][:active_profile_id]).to eq('x')
        expect(locator.read_system[:session_id]).to eq(id)
        # The saved shown tail is read straight from the job's replay file.
        File.write(locator.job_replay_file_path(0),
                   JSON.generate([{ type: 'response', origin: 'session_manager', content: 'main shown' }]))
        expect(saver.replay_tail_of(0).first[:content]).to eq('main shown')
      end
    end

    it 'names a saved id with no live Job under it as dropped' do
      Dir.mktmpdir do |dir|
        id = 'd1d1d1d1-0000-0000-0000-000000000000'
        locator = SessionLocator.new(dir, session_id: id)
        saved_registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main = saved_registry.add_job(kind: :main)
        child = saved_registry.add_job(kind: :sub_agent, requested_by: main)
        child.finish('answer')
        saved_registry.foreground = main.id
        saved_system(dir, id, saved_registry)
        File.write(locator.job_session_file_path(1), JSON.generate({ messages: [] }))

        resumed = JobRegistry.new(logger: Logger.new(File::NULL))
        resumed.add_job(kind: :main)
        saver = SystemSaver.new(locator, resumed, settings:, logger: Logger.new(File::NULL))

        expect(saver.dropped_job_ids).to eq([1])
      end
    end

    it 'restores nothing for a #207 flat session (no per-job tree exists)' do
      Dir.mktmpdir do |dir|
        id = 'e2e2e2e2-0000-0000-0000-000000000000'
        locator = SessionLocator.new(dir, session_id: id)
        FileUtils.mkdir_p(File.dirname(locator.session_file_path))
        File.write(locator.session_file_path, JSON.generate({ session_id: id, messages: [] }))

        expect(SystemSaver.new(locator, JobRegistry.new(logger: Logger.new(File::NULL)), settings:, logger: Logger.new(File::NULL)).job_restores).to eq([])
      end
    end

    it 'restores nothing for an id with no saved session at all' do
      Dir.mktmpdir do |dir|
        saver = saver_for(dir, 'f3f3f3f3-0000-0000-0000-000000000000', JobRegistry.new(logger: Logger.new(File::NULL)), logger: Logger.new(File::NULL))

        expect(saver.job_restores).to eq([])
        expect(saver.dropped_job_ids).to eq([])
      end
    end

    # Index first: a resume enumerates it, so a job gone from it is gone.
    it 'remove_job drops the index entry and the job dir' do
      Dir.mktmpdir do |dir|
        id = 'b4b4b4b4-0000-0000-0000-000000000000'
        locator = SessionLocator.new(dir, session_id: id)
        saved_registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main = saved_registry.add_job(kind: :main)
        child = saved_registry.add_job(kind: :sub_agent, requested_by: main)
        child.finish('answer')
        saved_registry.foreground = main.id
        saved_system(dir, id, saved_registry)
        File.write(locator.job_session_file_path(1), JSON.generate({ messages: [] }))

        live = JobRegistry.new(logger: Logger.new(File::NULL))
        live.add_job(kind: :main)
        live.add_job(kind: :sub_agent, requested_by: live.job(0))
        live.foreground = live.job(0).id
        saver = SystemSaver.new(locator, live, settings:, logger: Logger.new(File::NULL))

        expect(saver.remove_job(1)).to eq(1)

        expect(File.directory?(locator.job_dir(1))).to be(false)
        expect(locator.read_system[:jobs].map { |j| j[:id] }).to eq([0])
        expect(live.job(1)).to be_nil
        expect(live.job(0)).not_to be_nil
      end
    end

    # The write-back is a read-modify-write of the index, and #886 makes it atomic
    # like every other record write: a kill mid-write used to leave a truncated
    # system.json, which raises on resume and hides the session from /sessions.
    it 'remove_job writes the index back through the atomic writer' do
      Dir.mktmpdir do |dir|
        id = 'c5c5c5c5-0000-0000-0000-000000000000'
        locator = SessionLocator.new(dir, session_id: id)
        saved_registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main = saved_registry.add_job(kind: :main)
        child = saved_registry.add_job(kind: :sub_agent, requested_by: main)
        child.finish('answer')
        saved_registry.foreground = main.id
        saved_system(dir, id, saved_registry)
        File.write(locator.job_session_file_path(1), JSON.generate({ messages: [] }))

        live = JobRegistry.new(logger: Logger.new(File::NULL))
        live.add_job(kind: :main)
        live.add_job(kind: :sub_agent, requested_by: live.job(0))
        live.foreground = live.job(0).id
        log = Logger.new(File::NULL)
        saver = SystemSaver.new(locator, live, settings:, logger: log)

        expect(AtomicWrite).to receive(:write)
          .with(locator.system_file_path, a_kind_of(String), logger: log)
          .and_call_original

        expect(saver.remove_job(1)).to eq(1)
        expect(locator.read_system[:jobs].map { |j| j[:id] }).to eq([0])
      end
    end

    it 'remove_job of a never-saved job just drops it from the live registry' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: registry.job(0))
      saver = SystemSaver.new(SessionLocator.new('no-such-dir', session_id: 'no-such-id'), registry, settings:, logger: Logger.new(File::NULL))

      expect(saver.remove_job(child.id)).to eq(child.id)
      expect(registry.job(child.id)).to be_nil
    end
  end

  # The chain half of a save: every job with an agent is written, whatever its
  # status. Gating on finished? left every background chain unwritten (a job that
  # ran a turn and was never :done is still :pending), and a resume then had no
  # chain to rebuild - only the foreground job came back.
  describe 'save_run writes every job chain (issue #548)' do
    it 'writes a pending background job chain (not only the foreground one)' do
      Dir.mktmpdir do |dir|
        locator  = SessionLocator.new(dir, session_id: JOB_RUN_ID)
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main     = registry.add_job(kind: :main)
        sub      = registry.add_job(kind: :sub_agent, requested_by: main)
        sub.attach_turn_engine(job_agent(dir, 'sub-agent chain'))
        expect(sub.finished?).to be(false)

        SystemSaver.new(locator, registry, settings:, logger: Logger.new(File::NULL)).save_run

        # The chain of a run-level save lands in the job's own messages.json
        # (#650); session.json keeps the metadata.
        chain_path = locator.job_messages_file_path(sub.id)
        expect(File.file?(chain_path)).to be(true)
        chain = JSON.parse(File.read(chain_path), symbolize_names: true)
        expect(chain.map { |m| m[:content] }).to include('sub-agent chain')
      end
    end

    # A run-level save (the /save and exit write) used to log NOTHING: the
    # console ack was the only trace and a resumed run's own log stayed silent.
    it 'logs each job write and the system write when a logger is given' do
      Dir.mktmpdir do |dir|
        locator  = SessionLocator.new(dir, session_id: JOB_RUN_ID)
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main     = registry.add_job(kind: :main)
        main.attach_turn_engine(job_agent(dir, 'main chain'))
        log   = StringIO.new
        saver = SystemSaver.new(locator, registry, settings:, logger: Logger.new(log))

        saver.save_run

        lines = log.string.lines
        expect(lines).to include(a_string_matching(/job 0 saved \(run save\)/))
        expect(lines).to include(a_string_matching(/system saved: 1 job\(s\) \(system\.json\)/))
      end
    end

    # issue #766: the per-job line follows the WRITE. A second save_run finds
    # every file already on disk, writes nothing, and logs no per-job line -
    # but the system line still names every job the save covered.
    it 'logs no per-job line when a second save_run changed nothing' do
      Dir.mktmpdir do |dir|
        locator  = SessionLocator.new(dir, session_id: JOB_RUN_ID)
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main     = registry.add_job(kind: :main)
        main.attach_turn_engine(job_agent(dir, 'main chain'))
        log   = StringIO.new
        saver = SystemSaver.new(locator, registry, settings:, logger: Logger.new(log))

        saver.save_run
        expect(log.string).to include('job 0 saved (run save)')
        log.truncate(0)
        log.rewind

        saver.save_run

        expect(log.string).not_to include('job 0 saved (run save)')
        expect(log.string).to include('system saved: 1 job(s)')
      end
    end

    # A mid-run /save must NOT read a chain another thread is mutating: the job
    # whose worker has a round running is ASKED (a :save event on its own queue)
    # and main writes the rest - a parked worker mutates nothing.
    it 'asks the job whose worker has a round running, writing a parked one' do
      Dir.mktmpdir do |dir|
        locator  = SessionLocator.new(dir, session_id: JOB_RUN_ID)
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main     = registry.add_job(kind: :main)
        main.attach_turn_engine(job_agent(dir, 'main chain'))
        busy     = registry.add_job(kind: :sub_agent, requested_by: main)
        busy.attach_turn_engine(job_agent(dir, 'busy chain'))
        parked   = registry.add_job(kind: :sub_agent, requested_by: main)
        parked.attach_turn_engine(job_agent(dir, 'parked chain'))
        busy_worker   = Worker.new(registry: registry, job: busy, logger: Logger.new(File::NULL))
        busy_worker.start
        parked_worker = Worker.new(registry: registry, job: parked, logger: Logger.new(File::NULL))
        parked_worker.start
        # A worker parked in its pop admits and performs the ask at once, so
        # block the busy one on a round: the ask stays queued for its worker.
        busy_worker.submit_block(kind: :compact, block: -> { sleep 2 })
        sleep 0.4
        begin
          SystemSaver.new(locator, registry, settings:, logger: Logger.new(File::NULL)).save_run

          # The busy job's own file was NOT written by main.
          expect(File.file?(locator.job_session_file_path(busy.id))).to be(false)
          # The ask is queued for the job's own worker to perform. Reading the
          # staged window is that worker thread's privilege (EventQueue raises
          # for any other thread), so main-side proof is only "not empty".
          expect(busy.inbox_empty?).to be(false)
          # A parked worker mutates nothing, so main writes its job.
          expect(File.file?(locator.job_session_file_path(parked.id))).to be(true)
          # So is the quiescent one.
          expect(File.file?(locator.job_session_file_path(main.id))).to be(true)
        ensure
          busy_worker.stop
          parked_worker.stop
        end
      end
    end
  end

  # A resumed job the registry still holds is in the fresh index, so never pruned.
  describe 'prune_stale_job_dirs (issue #557)' do
    def jobs_on_disk(dir, id)
      Dir.glob(File.join(SessionLocator.new(dir, session_id: id).job_dir(''), '*'))
         .select { |d| File.directory?(d) }
         .map { |d| File.basename(d).to_i }
         .sort
    end

    it 'removes a dir whose job is no longer in the index, keeping index jobs' do
      Dir.mktmpdir do |dir|
        id = 'c5c5c5c5-0000-0000-0000-000000000000'
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        registry.add_job(kind: :main)
        # Index names only job 0 (job 1 never made it in). Both dirs exist on
        # disk: jobs/1/ is the stale one a drop left behind.
        saved = JobRegistry.new(logger: Logger.new(File::NULL))
        saved.add_job(kind: :main)
        saver_for(dir, id, saved, logger: Logger.new(File::NULL)).write_system_files(session_h(id, dir))
        FileUtils.mkdir_p(SessionLocator.new(dir, session_id: id).job_dir(0))
        FileUtils.mkdir_p(SessionLocator.new(dir, session_id: id).job_dir(1))
        saver_for(dir, id, registry, logger: Logger.new(File::NULL)).prune_stale_job_dirs
        expect(jobs_on_disk(dir, id)).to eq([0])
      end
    end

    it 'is a no-op for a #207 flat session (no jobs/ tree to prune)' do
      Dir.mktmpdir do |dir|
        id = 'd6d6d6d6-0000-0000-0000-000000000000'
        locator = SessionLocator.new(dir, session_id: id)
        FileUtils.mkdir_p(File.dirname(locator.session_file_path))
        File.write(locator.session_file_path, JSON.generate({ session_id: id, messages: [] }))
        expect { SystemSaver.new(locator, JobRegistry.new(logger: Logger.new(File::NULL)), settings:, logger: Logger.new(File::NULL)).prune_stale_job_dirs }.not_to raise_error
      end
    end
  end

  # The crash hole (#725). Every mid-run save path writes only a job's CHAIN half,
  # so the system half - the index, each job.json, each replay.json - existed only
  # in the exit save or an explicit /save. A fatal crash therefore hid every job
  # started since then: a resume enumerates the stale index, and the next run's
  # prune_stale_job_dirs then DELETES the chain dirs it never named. The run's save
  # heartbeat now refreshes this half; #save_system_half is that write.
  describe 'the system half alone, mid-run (issue #725)' do
    # Only the chain files of these jobs, as bytes - the record files the beat
    # rewrites live in the same dirs, so they are not part of this snapshot.
    def chain_bytes(locator, job_ids)
      job_ids.flat_map do |id|
        [locator.job_session_file_path(id), locator.job_messages_file_path(id)]
      end.filter_map { |f| [f, File.binread(f)] if File.file?(f) }.to_h
    end

    it 'names a job only its chain writer has reached, leaving every chain byte alone' do
      Dir.mktmpdir do |dir|
        locator  = SessionLocator.new(dir, session_id: JOB_RUN_ID)
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main     = registry.add_job(kind: :main)
        main.attach_turn_engine(job_agent(dir, 'main chain'))
        saver = SystemSaver.new(locator, registry, settings:, logger: Logger.new(File::NULL))
        saver.save_run

        # The run starts a job; only its own auto-save has reached it, so its chain
        # half is on disk and nothing in the index names it.
        child = registry.add_job(kind: :command, requested_by: main)
        FileUtils.mkdir_p(locator.job_dir(child.id))
        File.write(locator.job_messages_file_path(child.id),
                   JSON.generate([{ role: 'user', content: 'child chain' }]))
        File.write(locator.job_session_file_path(child.id), JSON.generate({ version: 1 }))

        # A resume of a run killed here would not see the job at all: the index it
        # reads is the one that last full save wrote.
        reader = SystemSaver.new(locator, JobRegistry.new(logger: Logger.new(File::NULL)),
                                 settings:, logger: Logger.new(File::NULL))
        expect(reader.job_restores.map { |r| r[:id] }).to eq([0])

        before = chain_bytes(locator, [0, child.id])
        expect(saver.save_system_half).to eq(JOB_RUN_ID)

        # The job is in the index, so a resume rebuilds it from the chain its own
        # writer put on disk.
        expect(locator.read_system[:jobs].map { |e| e[:id] }).to eq([0, child.id])
        restored = SystemSaver.new(locator, JobRegistry.new(logger: Logger.new(File::NULL)),
                                   settings:, logger: Logger.new(File::NULL)).job_restores
        expect(restored.map { |r| r[:id] }).to eq([0, child.id])
        expect(restored.last[:session][:messages].first[:content]).to eq('child chain')
        # And the beat wrote no chain: it asked the record half without the chain.
        expect(chain_bytes(locator, [0, child.id])).to eq(before)
      end
    end

    it 'a beat whose system record is unchanged writes nothing at all' do
      Dir.mktmpdir do |dir|
        locator  = SessionLocator.new(dir, session_id: JOB_RUN_ID)
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main     = registry.add_job(kind: :main)
        main.attach_turn_engine(job_agent(dir, 'main chain'))
        saver = SystemSaver.new(locator, registry, settings:, logger: Logger.new(File::NULL))
        expect(saver.save_system_half).to eq(JOB_RUN_ID)

        File.write(locator.system_file_path, 'hand-written')
        expect(saver.save_system_half).to be_nil
        expect(File.read(locator.system_file_path)).to eq('hand-written')
      end
    end
  end

  # A resume has to rebuild a peer's type or it comes back read-only. The type rides
  # job.json, which already carries the job's kind, status, launch and edges.
  describe 'the job type a saved job carries (issue #731)' do
    it 'comes back through job_restores as the job it was' do
      Dir.mktmpdir do |dir|
        locator  = SessionLocator.new(dir, session_id: JOB_RUN_ID)
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        main     = registry.add_job(kind: :main)
        writer   = registry.add_job(kind: :sub_agent, requested_by: main,
                                    launch: :spawn, type: :sub_agent_writer)
        main.attach_turn_engine(job_agent(dir, 'main chain'))
        writer.attach_turn_engine(job_agent(dir, 'writer chain'))
        SystemSaver.new(locator, registry, settings:, logger: Logger.new(File::NULL)).save_run

        reader = SystemSaver.new(locator, JobRegistry.new(logger: Logger.new(File::NULL)),
                                 settings:, logger: Logger.new(File::NULL))
        restored = reader.job_restores
        expect(restored.find { |r| r[:id] == writer.id }[:type]).to eq(:sub_agent_writer)
        expect(restored.find { |r| r[:id] == main.id }[:type]).to be_nil
      end
    end
  end
end
