# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'turn_engine'
require 'turn_engine_factory'
require 'job_registry'
require 'system_saver'
require 'file_list'
require 'session_locator'
require 'system_settings'

# TurnEngineFactory is the basis for MORE THAN ONE agent per run (issue #548): a Job
# is created empty and RECEIVES its TurnEngine, and the per-agent wiring a job cannot
# invent for itself (which job dir its save writes under, which system writer it
# delegates to) is done in one place.
# The ONE uuid a run has is the system session id: a job is named by its own
# jobs/<id>/ directory under it, never by a uuid of its own.
SESSION_ID = 'aaaaaaaa-0000-0000-0000-000000000000'

RSpec.describe TurnEngineFactory do
  let(:workdir) { Dir.mktmpdir('factory-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

  def settings
    SystemSettings.from_options(
      system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536)
  end

  def registry_with(*kinds)
    JobRegistry.new(logger: Logger.new(File::NULL)).tap do |registry|
      kinds.each { |kind| registry.add_job(kind:) }
    end
  end

  def factory(registry:, system_saver: nil)
    described_class.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: SESSION_ID),
      settings:,
      file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
      logger: Logger.new(File::NULL),
      system_saver:)
  end

  describe '#build_for (a job gets its own agent)' do
    it 'attaches a built turn_engine to the job and wires the job id onto its save' do
      registry = registry_with(:main)
      job      = registry.jobs.first
      turn_engine  = factory(registry: registry).build_for(job)

      expect(job.turn_engine).to be(turn_engine)
      expect(turn_engine.session_manager.job_id).to eq(job.id)
      # The TurnEngine reached the job, not a CLI-held reference (#286).
      expect(registry.foreground_job.turn_engine).to be(turn_engine)
    end

    it 'refuses to build a second turn_engine for a job that already has one' do
      registry = registry_with(:main)
      job      = registry.jobs.first
      factory(registry: registry).build_for(job)

      expect do
        factory(registry: registry).build_for(job)
      end.to raise_error(TurnEngineError, /job 0 already has a turn_engine/)
    end

    it 'refuses to attach to no job at all' do
      expect { factory(registry: registry_with(:main)).build_for(nil) }
        .to raise_error(TurnEngineError, /no job to attach a turn_engine to/)
    end

    # A second engine job is the point of this class: a non-main kind gets an
    # agent, and its own job id keeps its conversation in its OWN job dir.
    it 'gives a non-main job its own agent, wired to its own job id' do
      registry = registry_with(:main, :sub_agent)
      child    = registry.job(1)

      turn_engine = factory(registry: registry).build_for(child)

      expect(child.kind).to eq(:sub_agent)
      expect(child.turn_engine).to be(turn_engine)
      expect(turn_engine.session_manager.job_id).to eq(1)
      expect(registry.job(0).turn_engine).to be_nil
    end
  end

  # The run's owner adds a job AND its agent in one call, and the call is the
  # SAME for the main turn and for a second agent - only `kind` differs.
  describe '#add_turn_engine_job (a job and its agent in one step)' do
    it 'adds the job to the registry and gives it its own turn_engine' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job      = factory(registry: registry)
                   .add_turn_engine_job(kind: :main)

      expect(registry.jobs.map(&:id)).to eq([job.id])
      expect(registry.foreground).to eq(job.id)
      expect(job.kind).to eq(:main)
      expect(job.turn_engine).to be_a(TurnEngine)
      expect(job.turn_engine.session_manager.job_id).to eq(job.id)
    end

    it 'adds a second turn_engine job of its own kind under the SAME session id' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      build    = factory(registry: registry)
      main     = build.add_turn_engine_job(kind: :main)
      child    = build.add_turn_engine_job(kind: :sub_agent)

      expect(registry.jobs.map(&:id)).to eq([main.id, child.id])
      expect(child.id).to eq(1)
      expect(child.kind).to eq(:sub_agent)
      expect(child.turn_engine).to be_a(TurnEngine)
      expect(child.turn_engine).not_to be(main.turn_engine)
      expect(child.turn_engine.session_manager.job_id).to eq(1)
      # One uuid for the run: both agents address the same system session dir.
      expect(child.turn_engine.locator.session_id).to eq(main.turn_engine.locator.session_id)
      # Adding a job does not switch the foreground.
      expect(registry.foreground).to eq(main.id)
    end

    # A job's agent sees the run's real working directory: a sub-agent works IN
    # the project, and its own saved dir is reached through the locator + job id
    # (SessionSaver#write_own_job_session), not by being rooted there.
    it 'builds a job turn_engine over the run workdir, not over a saved dir' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      build    = factory(registry: registry)
      main     = build.add_turn_engine_job(kind: :main)
      child    = build.add_turn_engine_job(kind: :sub_agent)

      expect(main.turn_engine.file_list.workdir).to eq(workdir)
      expect(child.turn_engine.file_list.workdir).to eq(workdir)
      expect(child.turn_engine.session_manager.job_id).to eq(1)
      # The two agents share one session dir but write into different job dirs.
      expect(child.turn_engine.locator.session_id).to eq(main.turn_engine.locator.session_id)
    end

    it 'hands the job its own resume data, never the system record' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      resume   = { created_at: Time.now.iso8601,
                   messages: [{ role: 'user', content: 'job chain' }] }
      job      = factory(registry: registry)
                   .add_turn_engine_job(kind: :sub_agent,
                                    resume_data: resume)

      expect(job.turn_engine.session.chain.map(&:content))
        .to include('job chain')
    end
  end

  # config/tool_manifests.yml names every job kind and says what each may use
  # (issue #286). Each job has its OWN FileList (its own grant state), so what the
  # manifest guarantees is the NAME SET and the tool CLASS - the class is what says
  # the tool was built the run's way, not a separate restricted build.
  describe 'the tool manifest a job agent gets' do
    it 'restricts a kind the YAML names to exactly its list' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      build    = factory(registry: registry)
      main     = build.add_turn_engine_job(kind: :main)
      child    = build.add_turn_engine_job(kind: :sub_agent)

      # 'agent.*' is in the sub_agent manifest, so the launchers come from config
      # too: the depth-0 sub-agent (under the cap) has them registered and the
      # wildcard admits exactly what the full registry holds under agent.* (#631).
      admitted = ToolManifest.names_for(:sub_agent, main.turn_engine.tool_registry)
      expect(child.turn_engine.tool_registry.names).to eq(admitted)
      expect(admitted).to include('agent.explore', 'agent.close')
      expect(child.turn_engine.tool_registry.names - main.turn_engine.tool_registry.names)
        .to be_empty
    end
  # The launcher offer is bounded by DEPTH, not kind (issue #520 / #631): a job
  # still under max_spawn_depth is offered the agent.* tools and handed the run's
  # JobRegistry to back them; a job at the cap is offered neither.
  describe 'the launcher offer is bounded by nesting depth' do
    def nested_factory(max_depth)
      registry = JobRegistry.new(max_spawn_depth: max_depth, logger: Logger.new(File::NULL))
      build    = factory(registry: registry)
      main     = build.add_turn_engine_job(kind: :main)
      child    = build.add_turn_engine_job(kind: :sub_agent, requested_by: main)
      [main, child]
    end

    it 'offers the launchers and the registry to a sub-agent under the cap' do
      _main, child = nested_factory(3)
      expect(child.turn_engine.tool_registry.get('agent.explore')).not_to be_nil
      expect(child.turn_engine.registry).not_to be_nil
    end

    it 'gives a sub-agent at the cap neither the launchers nor the registry' do
      # max_spawn_depth 1: main (depth 0) may spawn, the child (depth 1) may not.
      main, child = nested_factory(1)
      expect(main.turn_engine.tool_registry.get('agent.explore')).not_to be_nil
      expect(child.turn_engine.tool_registry.get('agent.explore')).to be_nil
      expect(child.turn_engine.registry).to be_nil
    end
  end

  # config 'sub_agents.enabled: false' (#622) denies may_spawn to EVERY job,
  # the main one included: one lever hides the whole agent.* tool family and
  # withholds the run registry that backs it. It bounds STARTING peers, not
  # running a job - the jobs themselves still get their engines.
  describe 'the sub_agents.enabled master switch (issue #622)' do
    def disabled_factory
      described_class.new(
        registry: JobRegistry.new(logger: Logger.new(File::NULL)),
        locator: SessionLocator.new(workdir, session_id: SESSION_ID),
        settings: SystemSettings.from_options(
          system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE,
          sub_agents_enabled: false),
        file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
        logger: Logger.new(File::NULL),
        system_saver: nil)
    end

    it 'hides the launchers and withholds the registry from the MAIN job' do
      main = disabled_factory.add_turn_engine_job(kind: :main)

      expect(main.turn_engine.tool_registry.get('agent.explore')).to be_nil
      expect(main.turn_engine.tool_registry.get('agent.spawn')).to be_nil
      expect(main.turn_engine.registry).to be_nil
    end

    it 'still builds every job its own turn_engine' do
      build = disabled_factory
      main  = build.add_turn_engine_job(kind: :main)
      child = build.add_turn_engine_job(kind: :sub_agent, requested_by: main)

      expect(child.turn_engine).to be_a(TurnEngine)
      expect(child.turn_engine.registry).to be_nil
    end
  end


    it 'narrows the registry rather than rebuilding the tools' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job      = factory(registry: registry).add_turn_engine_job(kind: :sub_agent)

      expect(job.turn_engine.tool_registry.get('file.read').class)
        .to eq(Tools::FileReadTool)
      expect(job.turn_engine.tool_registry.get('git.log').class)
        .to eq(Tools::GitLogTool)
    end

    it 'gives a kind marked full everything the run built' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job      = factory(registry: registry).add_turn_engine_job(kind: :command)

      expect(job.turn_engine.tool_registry.names).to include('shell.run', 'file.write')
    end
  end

  # A job built fresh (a /jobs add) seeds its model from settings alone, where a
  # config DEFAULT model leaves active_profile_id nil. Without the run's own name on it,
  # the job's model display and the active_profile_id it then saves would both be nil.
  describe 'the model a fresh job agent seeds from' do
    def factory_with(registry:, options:)
      described_class.new(
        registry:,
        locator: SessionLocator.new(workdir, session_id: SESSION_ID),
        settings: SystemSettings.from_options(options),
        file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
        logger: Logger.new(File::NULL),
        system_saver: nil)
    end

    it 'names the profile the run resolved for a config-default model' do
      registry = registry_with(:main)
      factory  = factory_with(registry:, options: {
        system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE,
        default_profile_id: 'cfg-model',
        model_profiles: [{ name: 'cfg-model', id: 'cfg-model' }] })
      job = factory.add_turn_engine_job(kind: :sub_agent)

      expect(job.turn_engine.model_config.active_profile_id).to eq('cfg-model')
      expect(job.turn_engine.session_manager.active_profile_name).to eq('cfg-model')
    end
  end

  # The two routing axes of config 'sub_agents' are keyed on the SAME type axis and
  # are built over one catalogue: 'models' names a whole profile per type (#630),
  # 'params' moves single parameters on top of whatever that resolved (#714).
  def profile_factory(registry:, sub_agent_models: {}, sub_agent_params: {})
    described_class.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: SESSION_ID),
      settings: SystemSettings.from_options(
        system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE,
        default_profile_id: 'main',
        model_profiles: [
          { id: 'main', model: 'main-m', url: 'http://h/v1' },
          { id: 'cheap', model: 'cheap-m', url: 'http://h/v1', reasoning_effort: 'low', num_ctx: 8192 },
          { id: 'strong', model: 'strong-m', url: 'http://h/v1' }
        ],
        sub_agent_models:,
        sub_agent_params:),
      file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
      logger: Logger.new(File::NULL),
      system_saver: nil)
  end

  def routed_job(sub_agent_models: {}, sub_agent_params: {}, launch:)
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    build    = profile_factory(registry:, sub_agent_models:, sub_agent_params:)
    main     = build.add_turn_engine_job(kind: :main)
    [main, build.add_turn_engine_job(kind: :sub_agent, requested_by: main, launch:)]
  end

  # issue #630: a sub-agent can START on a different profile than the run, keyed by
  # its launch kind (config 'sub_agents.models'). The main job is never routed; a
  # /jobs add sub_agent (no launch) reads 'default'; an unknown id warns and keeps the
  # run profile. Routing goes through the job's own SessionManager#apply_profile, so
  # the chosen profile's params (context window, reasoning) ride along.
  describe 'the per-type model a sub-agent starts on (issue #630)' do
    it 'routes an agent.explore sub-agent to its explore profile' do
      _main, child = routed_job(sub_agent_models: { explore: 'cheap' }, launch: :explore)
      expect(child.turn_engine.model_config.active_profile_id).to eq('cheap')
      expect(child.turn_engine.model_config.model).to eq('cheap-m')
      expect(child.turn_engine.model_config.num_ctx).to eq(8192)
    end

    it 'routes an agent.spawn peer to its spawn profile' do
      _main, child = routed_job(sub_agent_models: { spawn: 'strong' }, launch: :spawn)
      expect(child.turn_engine.model_config.active_profile_id).to eq('strong')
    end

    it 'routes an unlaunched sub-agent (/jobs add) to the default profile' do
      _main, child = routed_job(sub_agent_models: { default: 'cheap' }, launch: nil)
      expect(child.turn_engine.model_config.active_profile_id).to eq('cheap')
    end

    it 'never routes the main job - it keeps the run profile' do
      main, _child = routed_job(sub_agent_models: { default: 'cheap', explore: 'cheap' }, launch: :explore)
      expect(main.turn_engine.model_config.active_profile_id).to eq('main')
    end

    it 'falls back to the run profile when the id names no configured profile' do
      _main, child = routed_job(sub_agent_models: { explore: 'does-not-exist' }, launch: :explore)
      expect(child.turn_engine.model_config.active_profile_id).to eq('main')
    end

    it 'keeps the run profile when nothing is configured' do
      _main, child = routed_job(sub_agent_models: {}, launch: :explore)
      expect(child.turn_engine.model_config.active_profile_id).to eq('main')
    end
  end

  # issue #714: the lightweight alternative to 'models' - name the PARAMETERS a
  # type starts with instead of a whole second profile. They are applied after the
  # profile step through the job's own ParamOverrides (the exact /param path), so a
  # params entry wins over whatever profile 'models' resolved, the inherited run
  # profile stays when 'models' names none, and no other job's parameters move.
  describe 'the per-type parameters a sub-agent starts with (issue #714)' do
    it 'moves num_ctx with no models entry at all (the run profile stays)' do
      _main, child = routed_job(launch: :explore,
                                sub_agent_params: { explore: { num_ctx: 32_768 } })

      expect(child.turn_engine.model_config.active_profile_id).to eq('main')
      expect(child.turn_engine.model_config.model).to eq('main-m')
      expect(child.turn_engine.model_config.num_ctx).to eq(32_768)
    end

    it 'beats the value the resolved profile set (params win over models)' do
      _main, child = routed_job(launch: :explore,
                                sub_agent_models: { explore: 'cheap' },
                                sub_agent_params: { explore: { num_ctx: 32_768 } })

      expect(child.turn_engine.model_config.active_profile_id).to eq('cheap')
      expect(child.turn_engine.model_config.model).to eq('cheap-m')
      expect(child.turn_engine.model_config.num_ctx).to eq(32_768)
    end

    it 'applies the default entry to an unlaunched sub-agent (/jobs add)' do
      _main, child = routed_job(launch: nil,
                                sub_agent_params: { default: { reasoning_effort: 'low' } })

      expect(child.turn_engine.model_config.reasoning_effort).to eq('low')
    end

    it 'lands as the job\'s own session overrides, so they save with its session' do
      _main, child = routed_job(launch: :spawn,
                                sub_agent_params: { spawn: { temperature: 0.2 } })

      overrides = child.turn_engine.session_manager.param_overrides
      expect(overrides.overridden?(:temperature)).to be(true)
      expect(overrides.effective(:temperature)).to eq(0.2)
      # The record the job's own session file carries, so a resume keeps it.
      expect(overrides.to_h[:temperature][:value]).to eq(0.2)
    end

    it 'leaves the main job and the other types on their own parameters' do
      build    = profile_factory(registry: JobRegistry.new(logger: Logger.new(File::NULL)),
                                 sub_agent_params: { explore: { num_ctx: 32_768 } })
      main     = build.add_turn_engine_job(kind: :main)
      explore  = build.add_turn_engine_job(kind: :sub_agent, requested_by: main, launch: :explore)
      peer     = build.add_turn_engine_job(kind: :sub_agent, requested_by: main, launch: :spawn)

      expect(explore.turn_engine.model_config.num_ctx).to eq(32_768)
      expect(main.turn_engine.model_config.num_ctx).to be_nil
      expect(peer.turn_engine.model_config.num_ctx).to be_nil
      expect(main.turn_engine.session_manager.param_overrides.to_h).to eq({})
    end
  end

  # The system half is written once by the run owner (the CLI) over the run
  # registry; a job SessionManager holds no saver of its own (#548).
  describe 'the system writer the factory holds' do
    it 'keeps the saver the caller passed over its own registry' do
      registry = registry_with(:main)
      saver    = SystemSaver.new(SessionLocator.new(workdir, session_id: SESSION_ID), registry, settings:, logger: Logger.new(File::NULL))
      built    = factory(registry: registry, system_saver: saver)

      expect(built.system_saver).to be(saver)
      expect(built.system_saver.registry).to be(registry)
    end
  end

  # issue #677: a sub-agent carries an identity block in its system message so it
  # knows it is not the primary agent; the foreground carries none. The nesting
  # line follows the depth allowance (may_spawn), not the kind.
  describe 'the sub-agent identity in the system message (issue #677)' do
    def nested_pair(max_depth: 3)
      registry = JobRegistry.new(max_spawn_depth: max_depth, logger: Logger.new(File::NULL))
      build    = factory(registry:)
      main     = build.add_turn_engine_job(kind: :main)
      child    = build.add_turn_engine_job(kind: :sub_agent, requested_by: main)
      [main, child]
    end

    it 'states the identity in a sub-agent but not in the main agent' do
      main, child = nested_pair
      expect(child.turn_engine.session.system_prompt).to include('You Are a Sub-Agent')
      expect(child.turn_engine.session.system_prompt).to include("job ##{child.id}")
      expect(main.turn_engine.session.system_prompt).not_to include('You Are a Sub-Agent')
    end

    it 'says a peer under the cap may start its own peers' do
      _main, child = nested_pair(max_depth: 3)
      expect(child.turn_engine.session.system_prompt)
        .to include('may start your own sub-agent peers')
    end

    it 'says a peer at the cap cannot start sub-agents' do
      # max_spawn_depth 1: main (depth 0) may spawn, the child (depth 1) may not.
      _main, child = nested_pair(max_depth: 1)
      expect(child.turn_engine.session.system_prompt)
        .to include('You sit at the nesting limit')
    end
  end

  # The type seam (#731): the type names a row of config/tool_manifests.yml, and both
  # the manifest a job is narrowed with and whose grants it gets follow from that row.
  describe 'the writing sub-agent type (issue #731)' do
    def writer_pair(type: :sub_agent_writer)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      build    = factory(registry:)
      main     = build.add_turn_engine_job(kind: :main)
      child    = build.add_turn_engine_job(kind: :sub_agent, requested_by: main,
                                       launch: :spawn, type:)
      [build, main, child]
    end

    it 'narrows the peer by the table entry its type names' do
      _build, _main, child = writer_pair

      expect(child.turn_engine.tool_registry.names).to include('file.write', 'shell.run')
      expect(child.turn_engine.tool_registry.names)
        .to eq(ToolManifest.names_for(ToolManifest::FULL, child.turn_engine.tool_registry))
    end

    it 'leaves a peer with no type on its kind read-only list' do
      _build, _main, child = writer_pair(type: nil)

      expect(child.turn_engine.tool_registry.names).not_to include('file.write', 'shell.run')
    end

    it 'raises for a type the table does not name' do
      build = factory(registry: JobRegistry.new(logger: Logger.new(File::NULL)))

      expect { build.add_turn_engine_job(kind: :sub_agent, type: :sub_agent_nope) }
        .to raise_error(TurnEngineError, /no tool manifest for job kind or type/)
    end

    it 'inherits the grants of the job that asked for it' do
      _build, main, child = writer_pair
      main.turn_engine.file_list.add_file('lib/hand.rb', :w)

      expect(child.turn_engine.file_list).to be(main.turn_engine.file_list)
      expect(child.turn_engine.file_list.writable?('lib/hand.rb')).to be true
    end

    it 'keeps a read-only peer on its own list, with none of the asker grants' do
      _build, main, child = writer_pair(type: nil)
      main.turn_engine.file_list.add_file('lib/hand.rb', :w)

      expect(child.turn_engine.file_list).not_to be(main.turn_engine.file_list)
      expect(child.turn_engine.file_list.writable?('lib/hand.rb')).to be false
    end

    it 'falls back to the run list for a writer with no requester to inherit from' do
      build  = factory(registry: JobRegistry.new(logger: Logger.new(File::NULL)))
      writer = build.add_turn_engine_job(kind: :sub_agent, type: :sub_agent_writer)

      # A resume rebuilds jobs before its edges are linked, so this is that shape.
      expect(writer.turn_engine.file_list).to be(build.file_list)
    end

    it 'states the writer may change files and drops the read-only claim' do
      _build, _main, child = writer_pair
      prompt = child.turn_engine.session.system_prompt

      expect(prompt).to include('You may create and change files')
      expect(prompt).not_to include('read-only tool set')
      expect(prompt).to include('ui.notify IS available')
    end

    it 'keeps the read-only wording for a peer with no type' do
      _build, _main, child = writer_pair(type: nil)
      prompt = child.turn_engine.session.system_prompt

      expect(prompt).to include('read-only tool set')
      expect(prompt).to include('You do not have the ui.notify tool')
      expect(prompt).not_to include('You may create and change files')
    end

    it 'keeps ONE identity sentence for both variants' do
      build   = factory(registry: JobRegistry.new(logger: Logger.new(File::NULL)))
      main    = build.add_turn_engine_job(kind: :main)
      plain   = build.add_turn_engine_job(kind: :sub_agent, requested_by: main)
      typed   = build.add_turn_engine_job(kind: :sub_agent, requested_by: main,
                                      type: :sub_agent_writer)
      prompts = [plain, typed].map { |job| job.turn_engine.session.system_prompt }

      expect(prompts).to all(include('You are a background sub-agent'))
      expect(prompts).to all(include('You are not the primary agent'))
    end
  end

  # The one writer every job delegates its system half to. Built over the run's
  # registry so a job's engine cannot write a one-job system.json: the record
  # DESCRIBES the registry it is handed, so any other registry writes an index
  # that is not the run's, and a resume of a multi-job run rebuilds the wrong
  # jobs.
  # The run owner (the CLI) builds the ONE SystemSaver over its registry and
  # hands it to every factory, so the factory is the sole system writer - it
  # never builds a second saver and a job manager never holds one (#548).
  describe 'the run system saver the factory holds' do
    it 'is the single saver the caller passed over the run registry' do
      registry = registry_with(:main)
      saver    = SystemSaver.new(SessionLocator.new(workdir, session_id: SESSION_ID), registry, settings:, logger: Logger.new(File::NULL))
      build    = factory(registry: registry, system_saver: saver)
      build.add_turn_engine_job(kind: :main)
      build.add_turn_engine_job(kind: :sub_agent)

      expect(build.system_saver).to be(saver)
      expect(build.system_saver.registry).to be(registry)
    end
  end

  # issue #687: the factory owns ONE Mcp::Manager for the run, so a declared
  # server connects once however many jobs the run holds.
  describe 'the shared MCP manager (issue #687)' do
    def mcp_factory(registry)
      described_class.new(
        registry:,
        locator: SessionLocator.new(workdir, session_id: SESSION_ID),
        settings: SystemSettings.from_options(
          system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536,
          mcp_servers: [{ name: 'fs', command: 'ruby', args: [], env: {} }]),
        file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
        logger: Logger.new(File::NULL),
        system_saver: nil)
    end

    it 'hands every job turn_engine the one manager the factory built' do
      build = factory(registry: registry_with(:main))
      main  = build.add_turn_engine_job(kind: :main)

      expect(build.mcp_manager).to be_a(Mcp::Manager)
      expect(main.turn_engine.mcp).to be(build.mcp_manager)
    end

    it 'connects a declared server once for the whole run' do
      tool = Struct.new(:name, :description, :input_schema)
                .new('ping', 'Ping', {})
      conn = instance_double('Mcp::ServerConnection')
      allow(conn).to receive(:connect).and_return([tool])
      allow(conn).to receive(:close)
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)

      registry = registry_with(:main)
      build    = mcp_factory(registry)
      main     = build.add_turn_engine_job(kind: :main)
      second   = build.add_turn_engine_job(kind: :command)

      expect(Mcp::ServerConnection).to have_received(:new).once
      expect(second.turn_engine.mcp).to be(main.turn_engine.mcp)
      expect(second.turn_engine.tool_registry.get('fs.ping')).to be_a(Mcp::ToolAdapter)
      expect(build.mcp_manager.servers.size).to eq(1)
    end

    # issue #756: servers a client publishes over ACP (session/new mcpServers)
    # join the declared list, so jobs built afterwards load them too.
    it 'registers wire-declared servers into the declared list' do
      build = factory(registry: registry_with(:main))
      wire  = { name: 'remote', command: 'ruby', args: [], env: {} }

      accepted = build.register_mcp_servers([wire])

      expect(accepted).to eq([wire])
      expect(build.settings.mcp_servers).to eq([wire])
    end

    it 'refuses a wire entry whose name the config already declared' do
      build = mcp_factory(registry_with(:main)) # declares 'fs'
      dup   = { name: 'fs', command: '/other', args: [], env: {} }

      accepted = build.register_mcp_servers([dup])

      expect(accepted).to eq([])
      expect(build.settings.mcp_servers.map { |s| s[:name] }).to eq(['fs'])
    end
  end
end
