# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'logger'
require 'job_registry'
require 'harness'
require 'harness_factory'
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
    @factory ||= HarnessFactory.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: LIST_SESSION_ID),
      settings: SystemSettings.from_options(
        system_file: Harness::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536),
      file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
      logger: Logger.new(File::NULL),
      system_saver: nil)
  end

  def main_job
    registry.job_factory = factory
    @main_job ||= factory.add_harness_job(kind: :main)
  end

  def tool
    @tool ||= Tools::AgentListTool.new(main_job.harness, logger: Logger.new(File::NULL))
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

    # A finished peer is closed: it is named in the compact hint, not rendered as
    # an open (messageable) row (issue #618).
    it 'lists finished peers as closed, not as open rows' do
      main = main_job
      live = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      dead = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      dead.finish(nil)

      out = tool.execute({})

      expect(out).to include("job ##{live.id} (")          # still an open row
      expect(out).to include('closed/finished peers')
      expect(out).to include("##{dead.id}")
      expect(out).not_to include("job ##{dead.id} (")      # not an open row
    end

    # A peer already trimmed past the retention cap is gone from the job list,
    # but the registry's bounded history still names it (issue #618).
    it 'names a trimmed peer from history in the closed hint' do
      main = main_job
      registry.history << JobRegistry::HistoryEntry.new(
        42, :sub_agent, :spawn, main.id, :finished, '', '', '')

      out = tool.execute({})

      expect(out).to include('closed/finished peers')
      expect(out).to include('#42')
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

      expect(tool.execute({})).to eq('you have no peer jobs of your own')
    end

    it 'refuses when the run gave this agent no registry' do
      main = main_job
      main.harness.registry = nil

      expect(tool.execute({})).to include('no registry')
    end
  end
end
