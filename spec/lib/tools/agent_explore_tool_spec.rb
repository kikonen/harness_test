# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'job_registry'
require 'turn_engine'
require 'turn_engine_factory'
require 'file_list'
require 'session_locator'
require 'system_settings'
require 'tools/agent_explore_tool'

# agent.explore (issue #286 Phase 1): the tool starts a read-only sub-agent job
# and returns its HANDLE. It never waits - a tool that blocked here would freeze
# the asking worker, which is the one shape the message-return design rules out.
# The findings arrive later as a delivery in the requester's own inbox and are
# injected at the requester's next request boundary as a message naming the job
# that sent them.
SESSION_ID = 'aaaaaaaa-0000-0000-0000-000000000000'

RSpec.describe Tools::AgentExploreTool do
  let(:workdir) { Dir.mktmpdir('explore-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

  # The run's ONE registry: the CLI hands it the factory that can add jobs, so a
  # job can ask for a peer. The factory is built over the SAME registry.
  def registry
    @registry ||= JobRegistry.new(logger: Logger.new(File::NULL))
  end

  def factory
    @factory ||= TurnEngineFactory.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: SESSION_ID),
      settings: SystemSettings.from_options(
        system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536),
      file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
      logger: Logger.new(File::NULL),
      system_saver: nil)
  end

  # The main job as the run builds it: its engine gets the registry, which is
  # what makes agent.explore part of its tool set at all.
  # The main job as the run builds it: the factory wires the registry and the job
  # id onto its engine, which is what makes agent.explore part of its tool set.
  def main_job
    registry.job_factory = factory
    @main_job ||= factory.add_turn_engine_job(kind: :main)
  end

  def tool
    @tool ||= Tools::AgentExploreTool.new(main_job.turn_engine, logger: Logger.new(File::NULL))
  end

  def run_tool(args)
    # Tool.push_status is a no-op with no worker, so a spec can call execute
    # directly; the return value is what the model reads.
    tool.execute(args)
  end

  describe 'the handle' do
    it 'starts a sub_agent job on the registry and returns its handle at once' do
      main = main_job
      allow(main.turn_engine.client).to receive(:chat)

      answer = run_tool('instruction' => 'find the parser')

      peer = registry.job(1)
      expect(peer.kind).to eq(:sub_agent)
      expect(peer.requested_by).to equal(main)
      expect(answer).to include("job ##{peer.id} started")
      expect(answer).to include('do not wait')
    end

    it 'names the asking job as the requester, not the foreground by guess' do
      main = main_job
      allow(main.turn_engine.client).to receive(:chat)

      run_tool('instruction' => 'x')

      expect(registry.job(1).requested_by).to equal(main)
    end

    # The instruction rides on the JOB as its mission, so a view can name what the
    # peer was asked once the tool-call that carried it is gone from the chain.
    it 'records the instruction as the peer job mission' do
      main_job
      allow(main_job.turn_engine.client).to receive(:chat)

      run_tool('instruction' => 'find the parser')

      expect(registry.job(1).mission).to eq('find the parser')
    end

    it 'refuses an empty instruction' do
      expect(run_tool('instruction' => '  ')).to eq('error: agent.explore needs an instruction')
    end

    it 'refuses when the run gave this agent no registry' do
      main = main_job
      main.turn_engine.registry = nil

      expect(tool.execute('instruction' => 'x')).to include('no registry')
    end

    it 'refuses when the run has no job builder' do
      main_job
      registry.job_factory = nil
      allow(registry).to receive(:spawn_job).and_return(nil)

      expect(tool.execute('instruction' => 'x')).to include('no job builder')
    end

    # The nesting guard (issue #520): spawn_job raises NestingLimitError past the
    # cap, and the tool turns it into an answer for the model rather than letting
    # it crash the round.
    it 'answers the model with the nesting error when the spawn is too deep' do
      main_job
      allow(registry).to receive(:spawn_job)
        .and_raise(JobRegistry::NestingLimitError, 'would exceed the nesting limit (max depth 3)')

      expect(tool.execute('instruction' => 'x')).to eq(
        'error: would exceed the nesting limit (max depth 3)')
    end
  end

  # #825: the peer's round can start the instant spawn_job posts it, before the
  # tool call returns - so the task takes its job from the post, never from the
  # local the tool assigns only after spawn_job returns.
  describe 'the task block carries its own job (issue #825)' do
    it 'builds the SubAgent on the job the round was posted for' do
      main_job
      seen = []
      allow(registry).to receive(:spawn_job) do |kind:, requester:, launch:, type:,
                                               mission: nil, &task|
        peer = factory.add_turn_engine_job(
          kind:, requested_by: requester, launch:, type:, mission:)
        # The synchronous call IS the race window: the round runs inside
        # spawn_job, before the tool could assign the returned handle.
        task.call(peer)
        peer
      end
      allow_any_instance_of(SubAgent).to receive(:run) do |agent|
        seen << agent.job
        nil
      end

      run_tool('instruction' => 'find the parser')

      expect(seen).to eq([registry.job(1)])
    end
  end

  # The whole point of the handle shape: the asking turn is still running while
  # the peer reads, and the answer reaches the asking turn as an injected
  # message rather than as this tool's return value.
  describe 'the round runs on the peer, not in this call' do
    it 'posts the work as a round on the peer worker and does not block' do
      main = main_job
      allow(main.turn_engine.client).to receive(:chat)
      allow(main.turn_engine.client).to receive(:tools_payload).and_return(nil)
      peer = nil
      allow(registry).to receive(:spawn_job) do |kind:, requester:, launch:, type:,
                                               mission: nil, &task|
        peer = factory.add_turn_engine_job(
          kind:, requested_by: requester, launch:, type:, mission:)
        # The job rides the call, as spawn_job itself does (issue #825).
        peer.worker.submit_block(kind: :task, block: -> { task.call(peer) })
        peer
      end

      answer = run_tool('instruction' => 'read the parser')
      allow(peer.turn_engine.client).to receive(:chat)
        .and_return({ choices: [{ message: { content: 'findings here', tool_calls: nil } }] })

      expect(answer).not_to include('findings here')
      # The peer's own worker took the round and finished the job with its result.
      deadline = Time.now + 5
      until registry.jobs.any? { |job| job.finished? } || Time.now > deadline
        registry.tick
      end

      expect(registry.job(1).finished?).to be true
      expect(registry.job(1).result).to eq('findings here')
    end

    it 'delivers the findings into the asking job as a message naming the peer' do
      main = main_job
      main.mark_running
      allow(main.turn_engine.client).to receive(:chat)
      # This example claims the held delivery on the SPEC thread, so main's own
      # worker must not be reading that queue: its staged window belongs to the
      # first admit's thread forever (EventQueue#claim_worker_step), and which
      # thread wins is a 0.1s pop timeout. End it before the peer can answer.
      main.stop_worker
      peer = nil
      allow(registry).to receive(:spawn_job) do |kind:, requester:, launch:, type:,
                                               mission: nil, &task|
        peer = factory.add_turn_engine_job(
          kind:, requested_by: requester, launch:, type:, mission:)
        # The job rides the call, as spawn_job itself does (issue #825).
        peer.worker.submit_block(kind: :task, block: -> { task.call(peer) })
        peer
      end

      run_tool('instruction' => 'read the parser')
      allow(peer.turn_engine.client).to receive(:chat)
        .and_return({ choices: [{ message: { content: 'the parser is in lib/x.rb', tool_calls: nil } }] })

      deadline = Time.now + 5
      while main.pending_peer_deliveries.zero? && Time.now < deadline
        registry.tick
      end

      text, kind = main.take_held_notes.first
      expect(kind).to eq(:peer)
      expect(text).to include('Message from another agent')
      expect(text).to include('job #1')
      expect(text).to include('the parser is in lib/x.rb')
    end
  end

  # The ask is a boolean; what it means is a TYPE on the job, and the type names a row
  # of config/tool_manifests.yml. A reading ask names no type.
  describe 'the write flag' do
    def spawn_with(args)
      seen = :unset
      allow(registry).to receive(:spawn_job) do |kind:, requester:, launch:, type:,
                                               mission: nil, &_task|
        seen = type
        # No round is posted: these examples are about what the peer is BUILT as.
        factory.add_turn_engine_job(kind:, requested_by: requester, launch:, type:, mission:)
      end
      answer = run_tool(args)
      [seen, answer]
    end

    it 'names the writing type and builds the peer from it when write is true' do
      seen, answer = spawn_with('instruction' => 'own the parser', 'write' => true)
      peer = registry.job(1)

      expect(seen).to eq(:sub_agent_writer)
      expect(peer.type).to eq(:sub_agent_writer)
      expect(peer.turn_engine.tool_registry.get('file.write')).not_to be_nil
      expect(answer).to include('writer sub-agent')
    end

    it 'names no type and leaves the ask read-only when the flag is absent' do
      seen, answer = spawn_with('instruction' => 'read the parser')
      peer = registry.job(1)

      expect(seen).to be_nil
      expect(peer.type).to be_nil
      expect(peer.turn_engine.tool_registry.get('file.write')).to be_nil
      expect(answer).to include('read-only sub-agent')
    end
  end
end
