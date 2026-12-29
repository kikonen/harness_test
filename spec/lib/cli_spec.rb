# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'reline'
require 'cli'

# issue #189: the startup banner shows the session id and where its log is
# written, so the user can find context.log without guessing.
#
# issue #276: the rest of this file covers the bootstrap ORDER - the session
# id is resolved before the TurnEngine is constructed, so the log file, the
# history file and the session directory are all created under ONE id.

RSpec.describe CLI do
  let(:workdir) { Dir.mktmpdir }
  # #stdin is read by the worker build (Worker#prepare) and the loop's raw-stdin
  # hold; nil keeps both paths out of the way, as a real console with no stdin is.
  # #puts/#print/#flush are called by the idle modeline and by the status line the
  # run loop draws on every tick (issue #286).
  let(:ui) { instance_double(UI::Console, stdin: nil, flush: nil, print: nil) }
  let(:options) do
    {
      workdir:   workdir,
      # What CLIOptions.parse hands the CLI: the active model PROFILE NAME
      # (there are no models: configured here, so it is the raw -m id).
      active_profile_id: 'test-model',
      system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE
    }
  end

  def build_cli
    described_class.new(options, ui)
  end

  # run reads the idle prompt through MainLoop#read_prompt -> InputPath#read;
  # a #run spec that only checks the banner stubs the read so the loop exits
  # at once (status :eof).
  def stub_prompt_reader
    allow_any_instance_of(InputPath).to receive(:read).and_return(
      UI::Editor::EDITOR_RESULT.new(nil, :eof)
    )
  end

  # Seed a saved session in the issue #207 layout (issue #276) so a resume has
  # something real to resolve: <sessions>/<id>/session.json. active_profile_id is
  # nil by default - the "use whatever the config default is" state - because
  # these specs are about identity, not model profiles.
  def seed_saved_session(id, model: nil, yolo: false)
    dir  = File.join(workdir, '.harness', 'sessions', id)
    FileUtils.mkdir_p(dir)
    data = {
      session_id:    id,
      created_at:    Time.now.iso8601,
      system_prompt: 'saved system prompt',
      user_prompts:  3,
      messages:      [{ role: 'system', content: 'saved system prompt' },
                      { role: 'user', content: 'earlier prompt' },
                      { role: 'assistant', content: 'earlier reply' }],
      active_profile_id:  model,
      yolo:          yolo,
      workdir:       workdir
    }
    File.write(File.join(dir, 'session.json'), JSON.generate(data))
    dir
  end

  # A saved session WITH grants, so a resumed run has something to restore onto
  # its own FileList. Used by the startup-resume and standing-grant specs
  # (issue #384), so it lives at the top level like #seed_saved_session.
  def seed_saved_session_with_grants(id)
    dir  = File.join(workdir, '.harness', 'sessions', id)
    FileUtils.mkdir_p(dir)
    data = {
      session_id:    id,
      created_at:    Time.now.iso8601,
      system_prompt: 'saved system prompt',
      user_prompts:  2,
      messages:      [{ role: 'system', content: 'saved system prompt' },
                      { role: 'user', content: 'earlier prompt' }],
      yolo:          true,
      workdir:       workdir,
      access:        { both:  { files: ['lib/foo.rb'], dirs: [], flat_dirs: [] },
                       read:  { files: [], dirs: ['spec/lib'], flat_dirs: [] },
                       write: { files: [], dirs: [], flat_dirs: [] },
                       delete: { files: [], dirs: [], flat_dirs: [] } }
    }
    File.write(File.join(dir, 'session.json'), JSON.generate(data))
  end

  def session_dirs
    dir = File.join(workdir, '.harness', 'sessions')
    Dir.exist?(dir) ? Dir.children(dir).sort : []
  end

  # issue #276: identity is resolved before anything derived from it is
  # constructed, so on EVERY startup path the log file, the history file and
  # the session directory all sit under the same single id.
# #548: the main turn is built the SAME way a second agent will be - through
# TurnEngineFactory (the factory's first production caller). The main job takes
# id 0 and keeps the run's OWN FileList (its grants/digests are system-wide),
# while a later agent would get a fresh per-job list.
describe 'the main turn_engine is built via TurnEngineFactory (issue #548)' do
  it 'wires the factory-built main job with id 0 over the run FileList' do
    cli = build_cli
    cli.setup

    main = cli.registry.foreground_job
    expect(main.kind).to eq(:main)
    expect(main.id).to eq(0)
    expect(main.turn_engine).to be(cli.foreground_turn_engine)
    # The factory wired the job id onto the save.
    expect(cli.foreground_turn_engine.session_manager.job_id).to eq(0)
    # The main turn keeps the run's FileList (its access grants live there),
    # not a fresh per-job list.
    expect(cli.foreground_turn_engine.file_list).to be(cli.file_list)
  end
end

  # issue #623: the run's FileList is built in #initialize BEFORE the logger
  # used to exist, so its logger was nil and the first model-facing access grant
  # (file.read/write/dir.create) raised 'undefined method info for nil'. The
  # logger is now resolved first, so the FileList - and the main job's, which is
  # the same object - always carries a real one.
  describe 'the run FileList always has a real logger (issue #623)' do
    it 'is non-nil on the run FileList and the main job that shares it' do
      cli = build_cli
      cli.setup

      expect(cli.file_list.logger).not_to be_nil
      expect(cli.foreground_turn_engine.file_list.logger).not_to be_nil
      # The grant path that used to raise now logs cleanly instead.
      cli.file_list.add_file('lib/granted.rb', :rw)
      cli.file_list.revoke_grants('lib/granted.rb')
      # revoke_grants logs through the logger: the exact call that raised before.
      expect(File.read(cli.locator.session_log_path)).to include('grants revoked')
    end
  end

  describe 'identity-first bootstrap (issue #276)' do
    it 'a fresh run keys log and history to its own id, and saves no session dir' do
      cli  = build_cli
      cli.setup

      id   = cli.foreground_turn_engine.locator.session_id

      # #555: the log lives outside sessions/, so a run that saved nothing
      # leaves NO session dir (the old phantom dir is gone).
      expect(session_dirs).to eq([])
      expect(cli.locator.session_dir).to end_with(id)
      expect(File.file?(cli.locator.session_log_path)).to be true
      expect(cli.history.history_file).to eq(
        File.join(workdir, '.harness', 'sessions', id, 'harness_history')
      )
    end

    it '--resume puts log, history and session dir under the RESUMED id' do
      saved = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(saved)

      cli = described_class.new(options.merge(resume: saved[0, 8]), ui)
      cli.setup

      id  = cli.foreground_turn_engine.locator.session_id

      expect(id).to eq(saved)
      # Issue #135's symptom: a second (throwaway) directory for the fresh
      # random id the run threw away. There is no longer a fresh id to throw.
      expect(session_dirs).to eq([saved])
      expect(File.file?(cli.locator.session_log_path)).to be true
      expect(cli.history.history_file).to eq(
        File.join(workdir, '.harness', 'sessions', saved, 'harness_history')
      )
    end

    it 'a typo in --resume raises BEFORE any session directory exists' do
      expect {
        cli = described_class.new(options.merge(resume: 'deadbeef'), ui)
        cli.setup
      }.to raise_error(TurnEngineError, /no saved session matching 'deadbeef'/)

      # Nothing was built under a random id on the way to the failure.
      expect(session_dirs).to eq([])
    end

    it '--list-sessions lists from the locator without constructing a TurnEngine' do
      saved = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session(saved)
      allow(ui).to receive(:puts)

      # issue #299: initialize records the listing mode and returns BEFORE
      # setup, so no TurnEngine is built and no session dir is minted; #run
      # dispatches the listing and returns the exit status the entry point
      # turns into exit. No SystemExit around CLI.new any more.
      cli = described_class.new(options.merge(list_sessions: true, model: nil), ui)

      expect(cli.run).to eq(0)
      expect(cli.foreground_turn_engine).to be_nil

      expect(ui).to have_received(:puts).with(/Saved sessions \(1\)/)
      expect(ui).to have_received(:puts).with(/#{Regexp.escape(saved)}/)
      # Listing used to mint a fresh random id on the way (a TurnEngine was
      # constructed to read JSON files). It must not create any session dir.
      expect(session_dirs).to eq([saved])
    end
  end

  # issue #279: --delete-session removes one saved session and stops. Same
  # no-TurnEngine shape as --list-sessions: no session dir is minted, the run
  # never builds a TurnEngine, and a bad id raises TurnEngineError before deleting.
  describe 'delete-session mode (issue #279)' do
    it 'removes the whole session dir and exits 0 without building a TurnEngine' do
      saved  = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      dir    = seed_saved_session(saved)
      # Seed a log + history file inside it too - the whole dir must go.
      File.write(File.join(dir, 'context.log'), "log\n")
      File.write(File.join(dir, 'harness_history'), "/model x\n")
      allow(ui).to receive(:puts)

      cli = described_class.new(
        options.merge(delete_session: saved[0, 8], model: nil), ui)

      expect(cli.run).to eq(0)
      expect(cli.foreground_turn_engine).to be_nil

      expect(File.directory?(dir)).to be false
      expect(session_dirs).to eq([])
      expect(ui).to have_received(:puts).with(/Deleted session #{Regexp.escape(saved)}/)
    end

    it 'raises TurnEngineError for an unknown id and deletes nothing' do
      seed_saved_session('aaaaaaaa-bbbb-cccc-dddd-111111111111')
      allow(ui).to receive(:puts)

      cli = described_class.new(
        options.merge(delete_session: 'deadbeef', model: nil), ui)

      expect { cli.run }.to raise_error(TurnEngineError, /no saved session matching 'deadbeef'/)
      expect(session_dirs).to eq(['aaaaaaaa-bbbb-cccc-dddd-111111111111'])
    end

    it 'leaves the other saved sessions untouched' do
      keep = 'aaaaaaaa-bbbb-cccc-dddd-111111111111'
      gone = 'ffffffff-0000-1111-2222-333333333333'
      seed_saved_session(keep)
      seed_saved_session(gone)
      allow(ui).to receive(:puts)

      cli = described_class.new(
        options.merge(delete_session: gone, model: nil), ui)
      cli.process_args

      expect(session_dirs).to eq([keep])
    end
  end

  describe 'StartupBanner#session_log_path_display' do
    it 'is the per-session log path relative to the workdir' do
      cli = build_cli
      cli.setup

      id  = cli.foreground_turn_engine.locator.session_id

      expect(cli.send(:startup_banner).send(:session_log_path_display))
        .to eq(File.join('.harness', 'logs', "#{id}-context.log"))
    end
  end

  # issue #502: the line a user is told to run must be the line that works.
  # bin/harness is the launcher (it sets BUNDLE_GEMFILE and loads .env); a bare
  # `ruby turn_engine.rb` does neither. No -m because a resumed run restores the
  # session's OWN model profile, so naming one could only contradict it.
  describe '#resume_cli_string (issue #502)' do
    it 'names bin/harness and --resume, and no model' do
      cli = build_cli
      cli.setup
      id = cli.foreground_turn_engine.locator.session_id

      line = cli.send(:resume_cli_string, id)
      expect(line).to start_with('bin/harness')
      expect(line).not_to include('ruby turn_engine.rb')
      expect(line).not_to include('-m ')
      expect(line).to include("--resume #{id}")
      # The workdir IS this spec's Dir.mktmpdir, not Dir.pwd, so -d must appear:
      # bin/harness resumes in the CALLER's cwd, so a different workdir needs it.
      expect(line).to include("-d #{workdir}")
    end
  end

  # issue #282: the heavy construction lives in #setup. A resumed run is one
  # built at STARTUP under an id resolved from --resume (#276): the
  # id is settled BEFORE TurnEngine.new, so its conversation is restored during
  # construction. There is no mid-run resume - a live run never swaps identity.
  describe '#setup (issue #282)' do
    # A startup --resume run resumes under the saved id and restores its
    # conversation (the only resume path), with log/history under that id.
    it 'a startup --resume run resumes the saved conversation under its id' do
      saved = 'aabbccdd-1111-2222-3333-444444444444'
      seed_saved_session(saved)

      cli = described_class.new(options.merge(resume: saved), ui)
      cli.setup

      expect(cli.foreground_turn_engine.locator.session_id).to eq(saved)
      expect(cli.foreground_turn_engine.session.chain.map(&:content)).to include('earlier prompt')
      expect(cli.history.history_file).to eq(
        File.join(workdir, '.harness', 'sessions', saved, 'harness_history')
      )
    end

    # setup is idempotent about identity: a second call keeps the id the run
    # already owns and never mints a throwaway one (issues #123 / #135).
    it 'setup keeps the id this run already owns' do
      # fresh run: its own random id
      cli = build_cli
      cli.setup

      id  = cli.foreground_turn_engine.locator.session_id

      expect(cli.foreground_turn_engine.locator.session_id).to eq(id)
      # #555: an unsaved run leaves no session dir; identity is the id itself.
      expect(cli.locator.session_dir).to end_with(id)
    end
  end

  # issue #286: the JobRegistry is the system's own (the CLI builds it, registers the
  # main turn as job #0, and seeds/restore it from a resumed session's record).
  describe 'the run registry (issue #286)' do
    it 'builds the registry with the main turn as job #0' do
      cli = build_cli
      cli.setup

      expect(cli.registry).not_to be_nil
      expect(cli.registry.jobs.map(&:kind)).to eq([:main])
      expect(cli.registry.foreground).to eq(0)
    end

    it 'seeds the registry record and restores the foreground from a resumed session' do
      saved  = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      dir    = File.join(workdir, '.harness', 'sessions', saved)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, 'session.json'), JSON.generate({
        session_id: saved, created_at: Time.now.iso8601,
        system_prompt: 'saved prompt',
        messages: [{ role: 'system', content: 'saved prompt' },
                   { role: 'user', content: 'earlier' }],
        foreground_job: 0,
        replay_tail: [{ type: 'user', origin: 'user', content: 'do the thing' },
                      { type: 'list', origin: 'grant',
                        content: { title: 'Hosts:', items: [{ value: 'api.example' }] } }]
      }))

      cli = described_class.new(options.merge(resume: saved), ui)
      cli.setup

      tail = cli.registry.foreground_buffer.replay_tail

      expect(tail.map { |e| [e.type, e.origin] }).to eq([[:user, :user], [:list, :grant]])
      # The foreground job is a SYSTEM fact; #548 puts it on the CLI's SystemSaver.
      expect(cli.system_saver.foreground_job).to eq(cli.registry.foreground)
    end
  end

  # issue #548 merge gate: a REAL layered save (system.json + jobs/<id>/) must
  # round-trip back through --resume. Every other resume spec here seeds a
  # hand-built flat #207 session.json; this one writes the layered layout with
  # the real save_session and resumes it, proving SessionLocator#assemble_system
  # folds the job's session.json + replay.json back into one resume_data hash.
  # system.json carries NO messages key - the conversation lives only in
  # jobs/0/session.json - so a non-empty resumed conversation is the proof the
  # assembly read the job file. A model PROFILE is configured so the active
  # model resolves on BOTH runs (a bare -m id with no profile raises on resume's
  # restore_session_profile, unrelated to this round-trip).
  describe 'layered save/resume round-trip (issue #548)' do
    let(:layered_options) do
      options.merge(model_profiles: [{ name: 'test-model', id: 'test-model' }])
    end

    it 'resumes the conversation and replay tail a layered save wrote' do
      saver = described_class.new(layered_options, ui)
      saver.setup
      id = saver.locator.session_id

      saver.foreground_turn_engine.session.add_user('earlier prompt')
      saver.foreground_turn_engine.session.add_assistant('earlier reply')
      saver.registry.record_user_prompt('fix the parser')
      # The layered save is the run owner's single write (SystemSaver#save_run).
      saver.system_saver.save_run

      locator = SessionLocator.new(workdir, session_id: id)
      expect(File.file?(locator.system_file_path)).to be true
      expect(File.file?(locator.job_session_file_path(0))).to be true
      expect(File.file?(locator.job_messages_file_path(0))).to be true
      expect(File.file?(locator.job_replay_file_path(0))).to be true
      expect(File.file?(locator.job_file_path(0))).to be true
      # The conversation is NOT in system.json - it moved to the job's own file.
      system_data = JSON.parse(File.read(locator.system_file_path))
      expect(system_data).not_to have_key('messages')
      expect(system_data['jobs'].map { |j| j['id'] }).to eq([0])
      # The system records each job's conversation size so /sessions can report a
      # per-job breakdown from metadata alone (SystemRecord#jobs_for_save).
      expect(system_data['jobs'].map { |j| j['messages'] }).to eq([2])
      # #650: within the job dir the chain is its own file too - session.json is
      # the metadata (profile, overrides, stats) and carries no messages key.
      chain = JSON.parse(File.read(locator.job_messages_file_path(0)))
      expect(chain.map { |m| m['content'] }).to include('earlier prompt')
      job_data = JSON.parse(File.read(locator.job_session_file_path(0)))
      expect(job_data).not_to have_key('messages')
      # Each job also gets its own record next to its conversation: the job's
      # facts and edges as ids, with no run UUID and no conversation.
      job_record = JSON.parse(File.read(locator.job_file_path(0)))
      expect(job_record['id']).to eq(0)
      expect(job_record['kind']).to eq('main')
      expect(job_record).not_to have_key('messages')
      expect(job_record).not_to have_key('session_id')

      resumed = described_class.new(layered_options.merge(resume: id), ui)
      resumed.setup

      expect(resumed.locator.session_id).to eq(id)
      contents = resumed.foreground_turn_engine.session.chain.map(&:content)
      expect(contents).to include('earlier prompt')
      expect(contents).to include('earlier reply')

      tail = resumed.registry.foreground_buffer.replay_tail
      expect(tail.map { |e| [e.type, e.origin, e.content] })
        .to include([:user, :user, 'fix the parser'])
    end

    # issue #670: a tag set on the run's locator is saved into system.json, then
    # --resume <tag> resolves that session and restores the tag on the new locator.
    it 'saves the tag and resumes by --resume <tag>' do
      saver = described_class.new(layered_options, ui)
      saver.setup
      id = saver.locator.session_id
      saver.locator.tag = 'demo-run'
      saver.foreground_turn_engine.session.add_user('a tagged turn')
      saver.system_saver.save_run

      # Resolved by tag, not by id, and the tag comes back on the resumed locator.
      resumed = described_class.new(layered_options.merge(resume: 'demo-run'), ui)
      resumed.setup

      expect(resumed.locator.session_id).to eq(id)
      expect(resumed.locator.tag).to eq('demo-run')

      # A re-save keeps it, and the resume line names the tag over the long id.
      resumed.system_saver.save_run
      reader = SessionLocator.new(workdir)
      expect(reader.find_id!('demo-run')).to eq(id)
      expect(resumed.send(:resume_cli_string, id)).to include('--resume demo-run')
    end

    # issue #548: a save writes what a job's BUFFER holds, so a background job
    # whose saved tail was never read back would save an empty replay.json on the
    # resumed run's next save - the shape that made /replay report "nothing
    # recorded" for a job that had a record. Every retained job is seeded with
    # its OWN tail at resume, and the round trip has to survive a re-save.
    it 'round-trips a background job own replay tail through resume and re-save' do
      saver = described_class.new(layered_options, ui)
      saver.setup
      id = saver.locator.session_id
      allow(ui).to receive(:puts)

      main = saver.registry.job(0)
      main.turn_engine.session.add_user('main prompt')
      main.turn_engine.session.add_assistant('main reply')
      sub = saver.turn_engine_factory.add_turn_engine_job(
        kind: :sub_agent, requested_by: main)
      sub.turn_engine.session.add_user('sub prompt')
      sub.turn_engine.session.add_assistant('sub reply')
      # Each line goes to the job that owns it, which is what a save records.
      saver.registry.record_user_prompt('main line', job: main)
      saver.registry.record_user_prompt('sub line', job: sub)
      saver.system_saver.save_run

      locator = SessionLocator.new(workdir, session_id: id)
      expect(
        JSON.parse(File.read(locator.job_replay_file_path(0))).map { |e| e['content'] }
      ).to eq(['main line'])
      expect(
        JSON.parse(File.read(locator.job_replay_file_path(1))).map { |e| e['content'] }
      ).to eq(['sub line'])

      resumed = described_class.new(layered_options.merge(resume: id), ui)
      resumed.setup

      expect(resumed.registry.jobs.map(&:id)).to eq([0, 1])
      expect(resumed.registry.job(1).buffer.replay_tail.map(&:content)).to eq(['sub line'])

      # The proof the seeding was real, not just present in memory: re-saving
      # over the same id must not blank the background job's record.
      resumed.system_saver.save_run
      expect(
        JSON.parse(File.read(locator.job_replay_file_path(1))).map { |e| e['content'] }
      ).to eq(['sub line'])
      expect(
        JSON.parse(File.read(locator.job_replay_file_path(0))).map { |e| e['content'] }
      ).to eq(['main line'])
    end
  end

  # A resumed run rebuilds EVERY job the saved system names - each at its saved
  # id, with its own agent and its own conversation - and states only the ids it
  # genuinely cannot (a job whose dir the retention rule dropped).
  describe 'per-job resume restore (issue #548)' do
    let(:layered_options) do
      options.merge(model_profiles: [{ name: 'test-model', id: 'test-model' }])
    end

    # requested_by / launch / statuses let a test seed a conversable (:spawn) peer
    # still OPEN and linked to its parent, the shape issue #286's resume must keep.
    def seed_layered_system(id, job_ids, foreground: 0, requested_by: {}, launch: {},
                            statuses: {}, missions: {})
      locator = SessionLocator.new(workdir, session_id: id)
      status_for = ->(j) { statuses.fetch(j, 'finished') }
      FileUtils.mkdir_p(File.dirname(locator.system_file_path))
      File.write(locator.system_file_path, JSON.generate({
        session_id: id, workdir:, next_id: job_ids.max + 1, foreground_job: foreground,
        created_at: Time.now.iso8601,
        jobs: job_ids.map { |j| { id: j, kind: j.zero? ? 'main' : 'sub_agent',
                                  status: status_for.(j), messages: 1, dir: "jobs/#{j}" } }
      }))
      job_ids.each do |j|
        FileUtils.mkdir_p(locator.job_dir(j))
        File.write(locator.job_session_file_path(j),
                   JSON.generate({ session_id: id,
                                   created_at: Time.now.iso8601,
                                   messages: [{ role: 'user', content: "job#{j} prompt" }] }))
        File.write(locator.job_file_path(j),
                   JSON.generate({ id: j, kind: j.zero? ? 'main' : 'sub_agent',
                                   status: status_for.(j), result: nil,
                                   requested_by: requested_by[j], launch: launch[j],
                                   mission: missions[j], dependencies: [] }))
        File.write(locator.job_replay_file_path(j),
                   JSON.generate([{ type: 'response', origin: 'session_manager',
                                    content: "job#{j} shown" }]))
      end
    end

    it 'rebuilds every saved job, each with its own agent and chain' do
      id = 'a1a1a1a1-1111-2222-3333-444444444444'
      seed_layered_system(id, [0, 1])
      allow(ui).to receive(:puts)

      cli = described_class.new(layered_options.merge(resume: id), ui)
      cli.setup

      expect(cli.registry.jobs.map(&:id)).to eq([0, 1])
      expect(cli.registry.foreground).to eq(0)
      expect(cli.registry.job(1).kind).to eq(:sub_agent)
      expect(cli.registry.job(1).status).to eq(:finished)
      # A restored job has its OWN agent holding its OWN saved conversation, so
      # switching to it reaches a real agent rather than an empty job.
      child = cli.registry.job(1).turn_engine
      expect(child).to be_a(TurnEngine)
      expect(child).not_to be(cli.foreground_turn_engine)
      expect(child.session_manager.job_id).to eq(1)
      expect(child.session.chain.map(&:content)).to include('job1 prompt')
    end

    # The startup restore traces (the posture/rate/palette lines each job's
    # resume logs through apply_resume_state) named no job: N saved jobs,
    # N near-identical groups of [main] lines, no identification (issue #842).
    # The trace names the job it restores in the MESSAGE itself.
    it 'names the job each restore trace restores it for' do
      id = 'a9a9a9a9-1111-2222-3333-444444444444'
      seed_layered_system(id, [0, 1])
      allow(ui).to receive(:puts)

      cli = described_class.new(layered_options.merge(resume: id), ui)
      cli.setup

      log = File.read(cli.locator.session_log_path)
      %w[yolo streaming markdown].each do |posture|
        expect(log).to match(/^.*\[INFO\] job 0: #{posture} posture restored/)
        expect(log).to match(/^.*\[INFO\] job 1: #{posture} posture restored/)
      end
      expect(log).to match(/^.*\[INFO\] job 0: output palette restored/)
      expect(log).to match(/^.*\[INFO\] job 1: output palette restored/)
      # No restore trace is left unnamed.
      expect(log).not_to match(/\[INFO\] (?!job )\w+ posture restored/)
    end

    # #548 C: the foreground job is rebuilt at its SAVED id (not always 0), with
    # its own saved chain and shown tail, and next_id continues past it (#548 A).
    it 'rebuilds the foreground at its saved non-zero id and continues numbering' do
      id = 'c3c3c3c3-1111-2222-3333-444444444444'
      seed_layered_system(id, [0, 1, 2], foreground: 2)
      allow(ui).to receive(:puts)

      cli = described_class.new(layered_options.merge(resume: id), ui)
      cli.setup

      # The main turn this run drives IS job 2 (the saved foreground), not job 0.
      expect(cli.registry.foreground).to eq(2)
      expect(cli.registry.jobs.map(&:id)).to eq([0, 1, 2])
      expect(cli.registry.job(2).turn_engine).to be(cli.foreground_turn_engine)
      contents = cli.foreground_turn_engine.session.chain.map(&:content)
      expect(contents).to include('job2 prompt')
      tail = cli.registry.foreground_buffer.replay_tail
      expect(tail.map(&:content)).to eq(['job2 shown'])
      # next_id is seeded from the saved record, so a new job lands after every
      # saved id (3 here: saved max was 2).
      expect(cli.registry.add_job(kind: :sub_agent).id).to eq(3)
      expect(cli.saved_jobs.map { |j| j[:id] }).to eq([0, 1, 2])
    end

    # The stuck-resume report (session e63caae8): a run interrupted mid-turn
    # saved job 0 as :running. A resume cannot restore a live round - no
    # thread of the new run is running anything - so the restored job must
    # not claim to be working.
    it 'a saved :running job resumes not running: a resume has no live round' do
      id = 'd4d4d4d4-1111-2222-3333-444444444444'
      seed_layered_system(id, [0, 1])
      system_path = SessionLocator.new(workdir, session_id: id).system_file_path
      system = JSON.parse(File.read(system_path), symbolize_names: true)
      system[:jobs].first[:status] = 'running'
      File.write(system_path, JSON.generate(system))
      allow(ui).to receive(:puts)

      cli = described_class.new(layered_options.merge(resume: id), ui)
      cli.setup

      expect(cli.registry.job(0).running?).to be false
      expect(cli.registry.job(0).status).not_to eq(:running)
      expect(cli.registry.job(1).status).to eq(:finished)
    end

    # issue #286: a conversable (:spawn) peer is never :finished, so the
    # retention rule always keeps and reloads it - but agent.list is
    # PARENT-SCOPED (requester_id == the parent). A resume that dropped the
    # requested_by edge orphaned the peer: its roster came back "no peer jobs
    # of your own" and the open peer looked gone. The saved edge must re-link.
    it 'restores the requested_by edge so a resumed peer stays its parent child' do
      id = 'e5e5e5e5-1111-2222-3333-444444444444'
      seed_layered_system(
        id, [0, 1], requested_by: { 1 => 0 }, launch: { 1 => 'spawn' },
        statuses: { 1 => 'pending' })
      allow(ui).to receive(:puts)

      cli = described_class.new(layered_options.merge(resume: id), ui)
      cli.setup

      peer = cli.registry.job(1)
      expect(peer.launch).to eq(:spawn)
      expect(peer.requested_by).to be(cli.registry.job(0))
      expect(peer.requester_id).to eq(0)
      # agent.list's parent filter, run as the main job, now finds the peer.
      children = cli.registry.jobs.select { |j| j.requester_id == cli.registry.job(0).id }
      expect(children.map(&:id)).to eq([1])
    end

    # The mission is a job fact (#749): a save writes it into job.json and a resume
    # reads it back, so a resumed run's rosters still name what each peer was asked
    # even though the chain that carried the instruction is a different thing.
    it 'restores the mission a saved job recorded' do
      id = 'f6f6f6f6-1111-2222-3333-444444444444'
      seed_layered_system(
        id, [0, 1], requested_by: { 1 => 0 }, launch: { 1 => 'spawn' },
        statuses: { 1 => 'pending' }, missions: { 1 => 'find the parser in lib/x.rb' })
      allow(ui).to receive(:puts)

      cli = described_class.new(layered_options.merge(resume: id), ui)
      cli.setup

      expect(cli.registry.job(1).mission).to eq('find the parser in lib/x.rb')
      expect(cli.registry.job(0).mission).to be_nil
    end

    it 'restores nothing for a #207 flat session (no jobs/ tree to read)' do
      saved = 'b2b2b2b2-1111-2222-3333-444444444444'
      seed_saved_session(saved)

      cli = described_class.new(options.merge(resume: saved), ui)
      cli.setup

      expect(cli.saved_jobs).to eq([])
    end
  end

  # issue #607: the consent postures moved out of the banner into /about (their
  # content is tested in about_command_spec), so the banner stays quiet about them.
  describe 'startup banner - consent postures moved to /about (issue #607)' do
    it 'does not print the command consent line in the shortened banner' do
      cli = build_cli
      allow(ui).to receive(:puts)
      stub_prompt_reader

      cli.run

      expect(ui).not_to have_received(:puts).with(/^Command consent:/)
      expect(ui).to have_received(:puts).with(/^TurnEngine ready/)
    end

    it 'does not print the file consent line in the shortened banner' do
      cli = build_cli
      allow(ui).to receive(:puts)
      stub_prompt_reader

      cli.run

      expect(ui).not_to have_received(:puts).with(/^File consent:/)
      expect(ui).to have_received(:puts).with(/^TurnEngine ready/)
    end
  end

  # issue #469: the Ctrl+C-at-prompt line used to bake "  [interrupted]" into
  # the emitted string. It is now the renderer's :ack role - same bytes, but
  # the pattern is the renderer's - and the run still exits cleanly so
  # history and the session save.
  describe 'CLI prompt interrupt line (issue #469)' do
    it 'renders the ack line through the renderer and exits 0' do
      cli = build_cli
      allow(ui).to receive(:puts)
      allow_any_instance_of(MainLoop).to receive(:run).and_raise(Interrupt)

      expect(cli.run).to eq(0)
      # Byte-identical to the pre-#469 hand-bracketed line.
      expect(ui).to have_received(:puts).with('  [interrupted]')
      # The quit path still says goodbye (the run was not aborted by the rescue).
      expect(ui).to have_received(:puts).with('Goodbye.')
    end
  end

  # issue #469 follow-up: the dropped-jobs aside is a :note role line - the
  # indent is the renderer's, and a long list may now wrap where the old
  # single puts did not. Bytes for one line are unchanged.
  describe '#report_dropped_jobs note line (issue #469 follow-up)' do
    it 'prints the aside with the renderer-owned indent, byte-identical' do
      stdout  = StringIO.new
      console = UI::Console.new(stdout: stdout, stdin: StringIO.new,
                                palette: UI::Palette.fetch('none'))
      cli = described_class.new(options, console)
      cli.setup
      saver = Object.new
      def saver.dropped_job_ids = [1, 2]
      cli.instance_variable_set(:@system_saver, saver)

      cli.send(:report_dropped_jobs)

      line = "  (jobs 1, 2 were dropped from this session - their output is not resumed)"
      expect(stdout.string).to eq("#{line}\n")
    end
  end

  # issue #553: the replay block is printed BEFORE the startup banner, so the
  # run's own facts stay one contiguous block instead of wrapping the replay.
  # resume.replay_on_startup (default on) gates the automatic redraw; /replay
  # still works when it is off.
  describe 'startup replay ordering (issue #553)' do
    # A saved session carrying a non-empty replay tail, so a resumed run has a
    # block to redraw. The tail content is arbitrary - the ordering is what is tested.
    def seed_saved_session_with_tail(id)
      dir = File.join(workdir, '.harness', 'sessions', id)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, 'session.json'), JSON.generate({
        session_id: id, created_at: Time.now.iso8601,
        system_prompt: 'saved prompt',
        messages: [{ role: 'system', content: 'saved prompt' },
                   { role: 'user', content: 'earlier' }],
        foreground_job: 0,
        replay_tail: [{ type: 'user', origin: 'user', content: 'do the thing' }]
      }))
      id
    end

    it 'draws the replay block before the banner facts on a resumed run' do
      saved = seed_saved_session_with_tail('f7931611-30b4-4b4b-aec6-f7083ef2942a')
      cli = described_class.new(options.merge(resume: saved), ui)
      stub_prompt_reader

      expect(ui).to receive(:puts).with(/^Resumed output/).ordered
      expect(ui).to receive(:puts).with(/^TurnEngine ready/).ordered
      expect(ui).to receive(:puts).at_least(:once)

      cli.run
    end

    it 'skips the replay block when resume.replay_on_startup is false' do
      saved = seed_saved_session_with_tail('f7931611-30b4-4b4b-aec6-f7083ef2942a')
      cli = described_class.new(
        options.merge(resume: saved, resume_replay_on_startup: false), ui)
      stub_prompt_reader
      allow(ui).to receive(:puts)

      cli.run

      expect(ui).not_to have_received(:puts).with(/^Resumed output/)
      expect(ui).to have_received(:puts).with(/^TurnEngine ready/)
    end
  end

  # issue #405 + #687: a resumed run compares the saved session's MCP tools
  # against what IT loaded, ONCE from the run's one shared manager.
  # ServerConnection is stubbed, as in the other MCP specs.
  describe 'resumed MCP saved-servers comparison (issues #405, #687)' do
    def fake_connection(tool_names)
      conn = instance_double('Mcp::ServerConnection')
      allow(conn).to receive(:connect).and_return(
        tool_names.map { |n|
          Struct.new(:name, :description, :input_schema).new(n, 'fake tool', {})
        }
      )
      allow(conn).to receive(:close)
      conn
    end

    def seed_saved_session_with_mcp(id, saved)
      dir = File.join(workdir, '.harness', 'sessions', id)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, 'session.json'), JSON.generate({
        session_id: id, created_at: Time.now.iso8601,
        system_prompt: 'saved prompt',
        messages: [{ role: 'system', content: 'saved prompt' }],
        workdir:,
        mcp_connected: saved
      }))
    end

    def resumed_cli(saved, declared_tools)
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session_with_mcp(id, saved)
      allow(Mcp::ServerConnection).to receive(:new)
        .and_return(fake_connection(declared_tools))

      cli = described_class.new(
        options.merge(resume: id,
                      mcp_servers: [{ name: 'fs', command: 'ruby', args: [], env: {} }]),
        ui)
      cli.setup
      [cli, id]
    end

    it 'says nothing extra when this run provides the saved tools' do
      cli, _id = resumed_cli(
        [{ 'name' => 'fs', 'transport' => 'stdio', 'tools' => ['fs.ping'] }],
        ['ping'])

      expect(cli.turn_engine_factory.mcp_manager.status_notes).to eq(
        ["MCP server 'fs' connected: 1 tool(s)"]
      )
    end

    it 'states it when the saved server is not declared in this run' do
      cli, _id = resumed_cli(
        [{ 'name' => 'old', 'transport' => 'stdio', 'tools' => ['old.read'] }],
        ['ping'])

      expect(cli.turn_engine_factory.mcp_manager.status_notes)
        .to include(a_string_including(
          "old (1 tool(s) in the saved session) is not declared in this run's config"
        ))
    end

    it 'names the saved tools a connected server no longer provides' do
      cli, _id = resumed_cli(
        [{ 'name' => 'fs', 'transport' => 'stdio',
           'tools' => %w[fs.ping fs.gone] }],
        ['ping'])

      expect(cli.turn_engine_factory.mcp_manager.status_notes)
        .to include(a_string_matching(/saved session are missing: fs\.gone/))
    end

    it 'reports only this run\'s own lines for a session with no saved servers' do
      id = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session_with_mcp(id, nil)
      allow(Mcp::ServerConnection).to receive(:new)
        .and_return(fake_connection(['ping']))

      cli = described_class.new(
        options.merge(resume: id,
                      mcp_servers: [{ name: 'fs', command: 'ruby', args: [], env: {} }]),
        ui)
      cli.setup

      expect(cli.turn_engine_factory.mcp_manager.status_notes).to eq(
        ["MCP server 'fs' connected: 1 tool(s)"]
      )
    end
  end

  # issue #449: MCP servers are the only source of tool-result images, so the
  # banner names the image posture ONLY when servers are declared - and it says
  # which of the two behaviours this run has (pixels to the model vs. a path to
  # a file under .harness/content). The real gem/subprocess is never touched:
  # ServerConnection is stubbed, as in the harness MCP specs.
  # issue #607: the image-posture line moved out of the banner into /about (its
  # content is tested in about_command_spec). The banner now stays quiet about it.
  describe 'startup banner - tool-result images moved to /about (issue #607)' do
    def fake_connection
      conn = instance_double('Mcp::ServerConnection')
      allow(conn).to receive(:connect).and_return([])
      allow(conn).to receive(:close)
      conn
    end

    def mcp_options(extra = {})
      options.merge(
        mcp_servers: [{ name: 'fs', command: 'ruby', args: [], env: {} }],
        **extra
      )
    end

    it 'does not print the image line in the shortened banner' do
      allow(Mcp::ServerConnection).to receive(:new).and_return(fake_connection)
      cli = described_class.new(mcp_options, ui)
      allow(ui).to receive(:puts)
      stub_prompt_reader

      cli.run
      expect(ui).to have_received(:puts).with(/^TurnEngine ready/)
      expect(ui).not_to have_received(:puts).with(/^Tool-result images:/)
    end
  end

  # issue #384: the run starts with a STANDING grant on the working directory,
  # so the model no longer asks per file. The grant is seeded at the CLI layer
  # only (FileList's own constructor default is unchanged), so the guard rules
  # are what these specs really test: a NAME guard survives a grant on an
  # ancestor, an OUTSIDE-workdir path is not covered, and the owner's own space
  # local/ IS covered here (the grant came from the user's own config) even
  # though the YOLO posture never reaches it (#274).
  describe 'standing file-access grant (issue #384)' do
    it 'covers a file inside the project for read, write and delete with no dialog' do
      cli = build_cli

      expect(cli.file_list.readable?('lib/foo.rb')).to be true
      expect(cli.file_list.writable?('lib/foo.rb')).to be true
      # Delete is seeded as its own tier (:d), not implied by :rw - a file
      # delete must not still ask (issue #92's mode stays independent).
      expect(cli.file_list.deletable?('analysis/246/repro.rb')).to be true
    end

    # The whole point of the guard: it is a NAME rule, so a recursive grant on
    # an ancestor never reaches a sensitive name sitting under it.
    it 'keeps sensitive names blocked despite the standing grant' do
      cli = build_cli

      expect(cli.file_list.readable?('.env')).to be false
      expect(cli.file_list.writable?('.git/config')).to be false
      expect(cli.file_list.deletable?('.harness/sessions/x/session.json')).to be false
      # A nested sensitive dir under a normal path is blocked too.
      expect(cli.file_list.readable?('sub/.git/config')).to be false
    end

    it 'does not cover a path outside the working directory' do
      cli = build_cli

      expect(cli.file_list.readable?('../outside.rb')).to be false
      expect(cli.file_list.writable?('../outside.rb')).to be false
    end

    # The owner's decision (2026-11-03): a standing grant a user DECLARED in
    # their own config covers local/ too - it is the decision, already made.
    # Contrast the posture, which never reaches it (#274 / protected_dirs).
    it 'covers the owner space local/ (a config grant, not a posture)' do
      cli = build_cli

      expect(cli.file_list.writable?('local/notes.md')).to be true
      expect(cli.file_list.deletable?('local/sub/deep.md')).to be true
    end

    # The opt-out key brings the old per-file consent back: nothing is seeded.
    it 'grants nothing when grant_workdir: false (per-file consent restored)' do
      cli = described_class.new(options.merge(grant_workdir: false), ui)

      expect(cli.file_list.access_grant_count).to eq(0)
      expect(cli.file_list.readable?('lib/foo.rb')).to be false
      expect(cli.file_list.deletable?('lib/foo.rb')).to be false
    end

    it 'is a real stored grant - it shows up in the access lists /grant and a save read' do
      cli = build_cli
      access = cli.file_list.accessible_paths

      expect(access[:both][:dirs]).to include(cli.file_list.workdir)
      expect(access[:delete][:dirs]).to include(cli.file_list.workdir)
    end

    # The seed runs BEFORE the TurnEngine restores a session (Session#restore
    # clears the list first), so a resumed run ends with exactly the grants its
    # session file saved: a /clear before saving is not silently undone by the
    # resume (the #105 rule that a grant must never come back from nowhere).
    it 'a resumed session keeps its own saved grants, not a fresh standing one' do
      saved = 'f7931611-30b4-4b4b-aec6-f7083ef2942a'
      seed_saved_session_with_grants(saved)

      cli = described_class.new(options.merge(resume: saved), ui)
      cli.setup

      stored = cli.file_list.accessible_paths

      expect(stored[:both][:files]).to eq([File.expand_path('lib/foo.rb', workdir)])
      expect(stored[:both][:dirs]).to be_empty
      expect(stored[:delete][:dirs]).to be_empty
      expect(cli.file_list.deletable?('local/notes.md')).to be false
    end

    # Conversely: a run that saved WITH the standing grant restores it, because
    # it is an ordinary stored grant in the session's access section.
    it 'a session saved with the standing grant restores it' do
      saved = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
      dir   = File.join(workdir, '.harness', 'sessions', saved)
      FileUtils.mkdir_p(dir)
      access = {
        both:   { files: [], dirs: [workdir], flat_dirs: [] },
        read:   { files: [], dirs: [], flat_dirs: [] },
        write:  { files: [], dirs: [], flat_dirs: [] },
        delete: { files: [], dirs: [workdir], flat_dirs: [] }
      }
      File.write(File.join(dir, 'session.json'), JSON.generate({
                   session_id: saved, created_at: Time.now.iso8601,
                   system_prompt: 'sp', user_prompts: 1, workdir: workdir,
                   messages: [{ role: 'system', content: 'sp' }], access: access
                 }))

      cli = described_class.new(options.merge(resume: saved), ui)

      expect(cli.file_list.writable?('lib/anything.rb')).to be true
      expect(cli.file_list.readable?('.env')).to be false
    end

    # issue #607: the file-consent line moved out of the banner into /about (its
    # content is tested in about_command_spec), so the banner stays quiet about it.
    it 'does not print the file consent line in the shortened banner' do
      cli = build_cli
      allow(ui).to receive(:puts)
      stub_prompt_reader

      cli.run

      expect(ui).not_to have_received(:puts).with(/^File consent:/)
      expect(ui).to have_received(:puts).with(/^TurnEngine ready/)
    end
  end

  describe '#run' do
    it 'prints the session id and its log path in the banner' do
      cli = build_cli
      cli.setup

      id  = cli.foreground_turn_engine.locator.session_id
      stub_prompt_reader

      expect(ui).to receive(:puts)
        .with(/Session: #{Regexp.escape(id)} \(log: .*context\.log\)/)
        .ordered
      expect(ui).to receive(:puts).at_least(:once)

      cli.run
    end

    # issue #341: a rules file that is not valid UTF-8 now LOADS (bad bytes
    # replaced) instead of crashing the run, so the banner has to say the
    # repair out loud - the prompt the model got is not byte-for-byte harness.md.
    it 'reports a repaired harness.md in the banner' do
      File.binwrite(File.join(workdir, 'harness.md'), "rule caf\xe9 keep 90 cols\n")
      cli = build_cli
      stub_prompt_reader

      expect(ui).to receive(:puts).with(
        '  [harness.md repaired: 1 invalid byte replaced - harness.md is not valid UTF-8]'
      ).ordered
      expect(ui).to receive(:puts).at_least(:once)

      cli.run
    end

    # issue #48: a declared MCP server that failed to start (or a tool whose name
    # collided) is reported in the banner, so the run never silently pretends its
    # MCP tools are available.
    it 'reports MCP status notes in the banner' do
      cli = build_cli
      cli.setup

      allow(cli.foreground_turn_engine).to receive(:mcp_status_notes).and_return(
        ["MCP server 'fs' failed to start (RuntimeError: boom)"]
      )
      stub_prompt_reader

      expect(ui).to receive(:puts).with(
        "  [mcp] MCP server 'fs' failed to start (RuntimeError: boom)"
      ).ordered
      expect(ui).to receive(:puts).at_least(:once)

      cli.run
    end

    # issue #298: run installs the resolved editor command on the shared
    # UI::Editor once, so every multiline read honours Ctrl+G. With nothing set
    # the global stays nil and Ctrl+G is left exactly as Reline has it.
    it 'installs the resolved editor command on UI::Editor' do
      opts = options.merge(editor: 'nvim -R')

      cli  = described_class.new(opts, ui)
      cli.setup

      allow(ui).to receive(:puts)
      stub_prompt_reader

      cli.run

      expect(UI::Editor.external_editor).to eq('nvim -R')
    end

    it 'leaves UI::Editor.external_editor nil when no editor is configured' do
      cli = build_cli
      allow(ui).to receive(:puts)
      stub_prompt_reader

      cli.run

      expect(UI::Editor.external_editor).to be_nil
    end

    # issue #409: a save that raises on the exit path is an unexpected crash.
    # The warning line alone told the user nothing, so the frames now go to
    # this session's context.log via ErrorText.detailed.
    it 'logs a failed auto-save WITH ITS FRAMES in the session log' do
      cli = build_cli
      cli.setup

      cli.foreground_turn_engine.session.add_user('keep this turn')
      # The exit-save now goes through the system's SystemSaver, not a single
      # SessionManager, so the raise belongs on the object the CLI actually calls.
      allow(cli.system_saver).to receive(:save_run).and_raise(RuntimeError, 'save exploded')
      allow(ui).to receive(:puts)
      stub_prompt_reader

      expect { cli.run }.not_to raise_error

      log = File.read(cli.locator.session_log_path)
      expect(log).to include('auto-save failed: RuntimeError: save exploded')
      expect(log).to include('cli_spec.rb')
    end
  end

  # issue #188: session saving was bound to "a prompt was sent". A run that
  # changed settings (e.g. /model) but sent no prompt saved nothing, so
  # --resume could not recover them and the typed command was
  # orphaned under a throwaway id. The exit-save now also fires when the run
  # changed state (a new history entry is the evidence).
  describe 'exit-save on a state change with no conversation (issue #188)' do
    def saved_run_entry(id)
      # issue #548: a save now writes system.json as the system's entry point.
      File.join(workdir, '.harness', 'sessions', id, 'system.json')
    end

    it 'saves the session when a command was typed but no prompt was sent' do
      Reline::HISTORY.clear
      Reline::HISTORY << '/model some-model'
      cli = build_cli
      allow(ui).to receive(:puts)
      stub_prompt_reader

      cli.run
      id = cli.foreground_turn_engine.locator.session_id

      expect(File.file?(saved_run_entry(id))).to be(true)
    end

    it 'saves nothing when the session is empty and no command was typed' do
      Reline::HISTORY.clear
      cli = build_cli
      allow(ui).to receive(:puts)
      stub_prompt_reader

      cli.run
      id = cli.foreground_turn_engine.locator.session_id

      # The session dir exists (the run wrote its context.log under the id),
      # but no system.json was written for a run that changed nothing.
      expect(File.exist?(saved_run_entry(id))).to be(false)
    end

    it 'still saves a normal conversation (the empty? path is unchanged)' do
      Reline::HISTORY.clear
      cli = build_cli
      cli.setup
      cli.foreground_turn_engine.session.add_user('a real prompt')

      allow(ui).to receive(:puts)
      stub_prompt_reader

      cli.run
      id = cli.foreground_turn_engine.locator.session_id

      expect(File.file?(saved_run_entry(id))).to be(true)
    end
  end

  # issue #695: the relaunch handshake. The harness.restart flag ends the run
  # like /exit does (through CommandHandler#exiting?), so by the time #run
  # decides the status the normal save path has run; EXIT_RELAUNCH is what
  # the bin/harness launcher loops on - and ONLY what it loops on.
  #
  # issue #727: the handoff is a FILE PATH on argv (--relaunch-file), never the
  # environment. The env form leaked to every child the run spawns: a spawn
  # wrapped in Bundler.with_unbundled_env restores the boot ENV, so the CLI's
  # ENV.delete was undone exactly where the child is spawned.
  describe 'relaunch exit status (issue #695)' do
    it 'exits EXIT_RELAUNCH when the tool set the request' do
      cli = build_cli
      cli.settings.request_relaunch!('merge: git merge --ff-only origin/master')
      allow(ui).to receive(:puts)
      stub_prompt_reader

      expect(cli.run).to eq(CLI::EXIT_RELAUNCH)
      # The request survives #run: it is the launcher's cue, not cleared here.
      expect(cli.settings.relaunch_requested?).to be true
    end

    it 'hands the launcher the id, the reason and the model note (per-invocation file)' do
      handoff = File.join(workdir, "relaunch-handoff")
      cli = described_class.new(options.merge(relaunch_file: handoff), ui)
      cli.setup
      cli.foreground_turn_engine.session.add_user('a real prompt')
      cli.settings.request_relaunch!('harness.restart', 'continue the rebase of #42')
      allow(ui).to receive(:puts)
      stub_prompt_reader

      expect(cli.run).to eq(CLI::EXIT_RELAUNCH)

      lines = File.read(handoff).split("\n", 3)
      expect(lines[0]).to eq(cli.locator.session_id)
      expect(lines[1]).to eq('harness.restart')
      expect(lines[2]).to eq('continue the rebase of #42')
    end

    it 'writes no handoff when nothing saved (the launcher must not resume a stranger)' do
      handoff = File.join(workdir, "relaunch-handoff")
      cli = described_class.new(options.merge(relaunch_file: handoff), ui)
      # A pending history entry would make the run a settings-only change and
      # save an id (issue #188) - the no-save state needs a clean history.
      Reline::HISTORY.clear
      cli.settings.request_relaunch!
      allow(ui).to receive(:puts)
      stub_prompt_reader

      expect(cli.run).to eq(CLI::EXIT_RELAUNCH)

      expect(File.file?(handoff)).to be false
    end

    # The relaunched run reads the handoff its predecessor wrote: line 2 is the
    # reason, line 3+ the model's note (multi-line, which is why the note goes
    # last and rides a file rather than argv).
    it 'a relaunched re-entry posts the restart prompt (generic + the model note)' do
      handoff = File.join(workdir, "relaunch-handoff")
      File.write(handoff, "previous-session\nharness.restart\nmid-rebase; re-run bin/rspec first")
      cli = described_class.new(options.merge(relaunch_file: handoff), ui)
      allow(ui).to receive(:puts)
      # #run builds the CommandHandler inside setup, so the stub must catch
      # whichever instance it creates.
      posted = []
      allow_any_instance_of(CommandHandler).to receive(:handle) do |_handler, input|
        posted << input
      end
      stub_prompt_reader
      stub_prompt_reader

      cli.run

      expect(posted.size).to eq(1)
      expect(posted.first).to match(/RESTART NOTE[\s\S]*harness\.restart[\s\S]*mid-rebase; re-run bin\/rspec first/)
    end

    # The read CONSUMES the file. It is per-invocation, so a re-entry that
    # exits 75 without saving would leave the previous run's id in it: the
    # launcher's no-id abort - the only break in its loop - could then never
    # fire and the session would be relaunched into forever.
    it 'consumes the handoff it read, so an unsaved relaunch cannot re-enter a stale id' do
      handoff = File.join(workdir, "relaunch-handoff")
      File.write(handoff, "previous-session\nharness.restart\nan older note")
      cli = described_class.new(options.merge(relaunch_file: handoff), ui)
      Reline::HISTORY.clear
      cli.settings.request_relaunch!
      allow(ui).to receive(:puts)
      allow_any_instance_of(CommandHandler).to receive(:handle)
      stub_prompt_reader

      expect(cli.run).to eq(CLI::EXIT_RELAUNCH)

      expect(File.read(handoff)).to be_empty
    end

    # The leak #727 is about: the handoff used to ride ENV, and a spec worker
    # started from a restarted session inherited it, so a CLI-building spec saw
    # a RESTART NOTE it never asked for. Nothing reads those names any more.
    it 'reads no handoff from the environment, whatever a parent left there' do
      cli = build_cli
      allow(ui).to receive(:puts)
      posted = []
      allow_any_instance_of(CommandHandler).to receive(:handle) do |_handler, input|
        posted << input
      end
      stub_prompt_reader

      begin
        ENV['HARNESS_RESTARTED']     = 'harness.restart'
        ENV['HARNESS_RESTART_NOTE'] = 'a note from the parent process'
        ENV['HARNESS_RELAUNCH_FILE'] = File.join(workdir, 'stale-handoff')
        cli.run
      ensure
        ENV.delete('HARNESS_RESTARTED')
        ENV.delete('HARNESS_RESTART_NOTE')
        ENV.delete('HARNESS_RELAUNCH_FILE')
      end

      expect(posted).to be_empty
    end

    it 'EXIT_RELAUNCH is the launcher\'s loop code and the pins match (bin/harness)' do
      expect(CLI::EXIT_RELAUNCH).to eq(75)
      launcher = File.read(File.expand_path('../../bin/harness', __dir__))
      expect(launcher).to include('-ne 75')
      # The FIRST run must carry the caller's arguments: the relaunch loop
      # nearly shipped with run_args=(--verbose), silently dropping every
      # flag (--resume, -m, --list-sessions...) from EVERY
      # launcher invocation, not just restarts.
      expect(launcher).to include('run_args=(--verbose "$@")')
      # The launcher consumes exactly what #run writes: pinned resume by the
      # handed-over id, and the handoff file's path on argv - which is where the
      # relaunched run reads the reason and the model's note from.
      expect(launcher).to include('--resume "$session_id"')
      expect(launcher).to include('--relaunch-file "$relaunch_file"')
      # And nothing rides the environment any more (issue #727).
      expect(launcher).not_to include('HARNESS_RESTARTED')
      expect(launcher).not_to include('HARNESS_RESTART_NOTE')
      expect(launcher).not_to include('HARNESS_RELAUNCH_FILE')
    end

    # The status reset must sit INSIDE the loop, ahead of the run: `|| status=$?`
    # never assigns on success, so a status left over from a relaunch kept the
    # loop re-entering - "the harness thinks forever that it is restarting".
    it 'resets the exit status inside the relaunch loop, ahead of the run (bin/harness)' do
      launcher = File.read(File.expand_path('../../bin/harness', __dir__))
      ahead_of_the_run = launcher.split('while true; do').last.to_s
                                  .split('bundle exec ruby').first.to_s

      expect(ahead_of_the_run).to include('status=0')
    end
  end

  # issue #827: under ACP stdout IS the protocol's wire, and the CLI's own
  # reports are not the only thing that would print there - the console is built
  # once, wrapping $stdout, and every terminal line goes through it. Under ACP it
  # writes into the session log instead, which is ours to keep: stderr belongs to
  # the client, which may discard it.
  describe 'the console under ACP (issue #827)' do
    # No injected ui here: the binding IS what these examples are about.
    around do |example|
      out, err = $stdout, $stderr
      $stdout = StringIO.new
      $stderr = StringIO.new
      begin
        example.run
      ensure
        $stdout, $stderr = out, err
      end
    end

    it 'captures the line in the session log, and keeps the wire clean' do
      cli = described_class.new(options.merge(acp: true))
      cli.ui.puts 'not for the client'

      expect($stdout.string).to be_empty
      expect($stderr.string).to be_empty
      expect(File.read(cli.locator.session_log_path))
        .to include('not for the client')
    end

    it 'keeps stdout for the terminal when ACP is off' do
      described_class.new(options).ui.puts 'for the user'

      expect($stdout.string).to include('for the user')
      expect($stderr.string).to be_empty
    end
  end

  # issue #836: under ACP $stdin IS the protocol's wire (Acp::Connection#run
  # reads it line by line). The console was handed that same $stdin, so a
  # UI::Console#gets would read a JSON-RPC frame off it and desync the wire
  # with no error on either side. The console now gets NO stdin under ACP:
  # #gets short-circuits on a nil stdin, so a path that tried gets an
  # immediate "no input" instead of stealing a frame.
  describe 'the console stdin under ACP (issue #836)' do
    it 'gives the console no stdin under ACP, so it cannot read the wire' do
      cli = described_class.new(options.merge(acp: true))

      expect(cli.ui.stdin).to be_nil
    end

    it 'hands the console the real stdin when ACP is off' do
      cli = described_class.new(options)

      expect(cli.ui.stdin).to eq($stdin)
    end
  end

  # The ACP way out runs in an `ensure`, where a raise REPLACES the exception
  # already leaving the method. A stuck MCP subprocess or an unreadable history
  # file must not swallow the run's real error - and neither may cost the
  # session its save.
  describe 'the ACP shutdown (issue #756)' do
    let(:wire_error) { RuntimeError.new('acp wire died') }
    let(:saves) { [] }
    let(:log) { StringIO.new }

    # The wire dies mid-run and the MCP close fails on the way out, so only the
    # wire's error may reach the caller - and it has to leave a record in the
    # log, which is the ONLY place a cleanup failure can be reported under ACP.
    # The history read is stubbed either way: the real one compares Reline's
    # PROCESS-GLOBAL buffer, which other examples in this file leave behind.
    def cli_with_a_dying_wire(history_unreadable: false)
      allow(SessionLogger).to receive(:build).and_return(Logger.new(log))
      allow_any_instance_of(Acp::Connection).to receive(:run).and_raise(wire_error)
      allow_any_instance_of(TurnEngineFactory).to receive(:close_mcp)
        .and_raise(IOError, 'stuck server')
      allow_any_instance_of(HistoryManager).to receive(:save) { saves << :save }
      pending = allow_any_instance_of(HistoryManager)
                .to receive(:has_pending_entries?)
      if history_unreadable
        pending.and_raise(IOError, 'unreadable history')
      else
        pending.and_return(false)
      end
      described_class.new(options.merge(acp: true))
    end

    it 'lets the wire error out when the cleanup raises too' do
      cli = cli_with_a_dying_wire

      expect { cli.run }.to raise_error(RuntimeError, 'acp wire died')
    end

    it 'records the failed close in the log instead of raising it' do
      cli = cli_with_a_dying_wire

      expect { cli.run }.to raise_error(RuntimeError, 'acp wire died')
      expect(log.string).to include('acp mcp close failed')
    end

    it 'still saves the session after a close that raised' do
      cli = cli_with_a_dying_wire

      expect { cli.run }.to raise_error(RuntimeError, 'acp wire died')
      expect(saves).to eq([:save])
    end

    it 'still saves when the history file cannot be read' do
      cli = cli_with_a_dying_wire(history_unreadable: true)

      expect { cli.run }.to raise_error(RuntimeError, 'acp wire died')
      expect(log.string).to include('acp history read failed')
      expect(saves).to eq([:save])
    end
  end
end
