# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'logger'
require 'job_registry'
require 'turn_engine'
require 'turn_engine_factory'
require 'file_list'
require 'session_locator'
require 'system_settings'
require 'tools/agent_list_tool'

# agent.list (issue #286 Step B, Increment 3): a PARENT-SCOPED roster of the peer
# jobs this job started - never a sibling or another parent's child. The point is
# re-discovery after compaction, so it is a fresh query, not remembered text.
LIST_SESSION_ID = 'cccccccc-0000-0000-0000-000000000000'

RSpec.describe Tools::AgentListTool do
  let(:workdir) { Dir.mktmpdir('list-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

  def registry
    @registry ||= JobRegistry.new(logger: Logger.new(File::NULL))
  end

  def factory
    @factory ||= TurnEngineFactory.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: LIST_SESSION_ID),
      settings: SystemSettings.from_options(
        system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536),
      file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
      logger: Logger.new(File::NULL),
      system_saver: nil)
  end

  def main_job
    registry.job_factory = factory
    @main_job ||= factory.add_turn_engine_job(kind: :main)
  end

  def tool
    @tool ||= Tools::AgentListTool.new(main_job.turn_engine, logger: Logger.new(File::NULL))
  end

  describe 'the roster is parent-scoped' do
    it 'lists the open peers this job started, with kind, status and lifetime' do
      main = main_job
      one_off  = registry.add_job(kind: :sub_agent, requested_by: main, launch: :explore)
      convers  = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)

      out = tool.execute({})

      expect(out).to include("job ##{one_off.id}")
      expect(out).to include('one-off')
      expect(out).to include("job ##{convers.id}")
      expect(out).to include('conversable')
    end

    # A finished/closed peer is NOT in the model's roster: it cannot be messaged,
    # and listing it wastes context. Dead history lives in /jobs history (issue #618).
    it 'omits finished peers from the roster entirely' do
      main = main_job
      live = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      dead = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      dead.finish(nil)

      out = tool.execute({})

      expect(out).to include("job ##{live.id} (")
      expect(out).not_to include("##{dead.id}")
    end

    # A job started by ANOTHER parent is not this job's peer: the roster must not
    # leak a sibling or another parent's child.
    it 'excludes another parent child and a bare sibling job' do
      main = main_job
      mine = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      other_parent = registry.add_job(kind: :main)
      not_mine = registry.add_job(kind: :sub_agent, requested_by: other_parent, launch: :spawn)

      out = tool.execute({})

      expect(out).to include("job ##{mine.id}")
      expect(out).not_to include("job ##{not_mine.id}")
    end

    it 'says so when this job has started no peers' do
      main_job

      expect(tool.execute({})).to eq('you have no open peer jobs')
    end

    it 'refuses when the run gave this agent no registry' do
      main = main_job
      main.turn_engine.registry = nil

      expect(tool.execute({})).to include('no registry')
    end
  end

  # issue #617: the roster carries what each peer's OWN agent runs on - the model
  # profile, reasoning effort and context use - the same cells the human /jobs
  # list shows, read through the shared AgentStats readers. A peer built without
  # an engine (the bare registry.add_job jobs above) has nothing to report, so
  # its line keeps the old compact form.
  describe 'the per-peer stats cells' do
    it 'shows model, reasoning effort and ctx for a peer that has run' do
      main = main_job
      peer = factory.add_turn_engine_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      peer.turn_engine.model_config.active_profile_name = 'gpt-probe'
      peer.turn_engine.model_config.num_ctx = 4096
      peer.turn_engine.session_manager.param_overrides.set(:reasoning_effort, 'low')
      peer.turn_engine.session.record_stats(
        usage: { prompt_tokens: 100, completion_tokens: 20, total_tokens: 120 })

      row = tool.execute({}).lines.find { |l| l.include?("job ##{peer.id}") }

      expect(row.strip).to eq(
        "job ##{peer.id} (sub_agent, pending, conversable, model=gpt-probe, reason=low, ctx=100/4096)")
    end

    # A peer whose agent has run no turn yet has no context to report - blank, not
    # a fabricated zero (model and effort are still known), so the ctx cell is
    # omitted rather than shown empty.
    it 'omits the ctx cell for a peer that has not run yet' do
      main = main_job
      peer = factory.add_turn_engine_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      peer.turn_engine.model_config.active_profile_name = 'plain-peer'
      peer.turn_engine.session_manager.param_overrides.set(:reasoning_effort, 'medium')

      row = tool.execute({}).lines.find { |l| l.include?("job ##{peer.id}") }

      expect(row.strip).to eq(
        "job ##{peer.id} (sub_agent, pending, conversable, model=plain-peer, reason=medium)")
      expect(row).not_to include('ctx=')
    end
  end

  # The mission is what makes the roster worth re-querying after a compaction:
  # the task each peer was started with, readable without the chain that carried
  # the spawning tool-call. It rides on the JOB, so this reads it off the job.
  describe 'the mission cell' do
    it 'names the task each peer was started with' do
      main = main_job
      peer = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn,
                              mission: 'find the parser in lib/x.rb')

      row = tool.execute({}).lines.find { |l| l.include?("job ##{peer.id}") }

      expect(row).to include('mission=find the parser in lib/x.rb')
    end

    # A job nobody asked for (a /jobs add, a rebuilt saved job) has no mission,
    # and like the blank stats cells the cell is left out rather than shown empty.
    it 'leaves the cell out for a peer with no mission' do
      main = main_job
      registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)

      expect(tool.execute({})).not_to include('mission=')
    end

    # The roster names the task, it does not restate it: a long instruction is
    # folded onto one line and head-cut, so one peer stays one line.
    it 'folds and head-cuts a long mission' do
      main = main_job
      registry.add_job(
        kind: :sub_agent, requested_by: main, launch: :spawn,
        mission: "first line\n#{'word ' * 40}second line")

      row = tool.execute({}).lines.find { |l| l.include?('mission=') }
      mission = row[/mission=(.+)\)$/, 1]

      expect(mission).not_to include("\n")
      expect(mission.length).to eq(Tools::AgentListTool::MISSION_WIDTH)
      expect(mission).to end_with('...')
      expect(mission).to start_with('first line word')
    end
  end
end
