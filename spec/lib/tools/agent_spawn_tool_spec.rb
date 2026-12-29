# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'job_registry'
require 'turn_engine'
require 'turn_engine_factory'
require 'file_list'
require 'session_locator'
require 'system_settings'
require 'tools/agent_spawn_tool'

# agent.spawn (issue #286 Step B, Increment 2): the launcher is agent.explore's
# shape on a CONVERSABLE lifetime. The peer runs the same read-only SubAgent
# round and answers asynchronously as a delivery, but its :done does NOT close
# it (launch: :spawn -> Job#closes_on_done? false) - the job and its worker stay
# open for a follow-up. The follow-up send/close are later increments; this spec
# pins only the launcher contract and the stay-open lifetime.
SPAWN_SESSION_ID = 'bbbbbbbb-0000-0000-0000-000000000000'

RSpec.describe Tools::AgentSpawnTool do
  let(:workdir) { Dir.mktmpdir('spawn-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

  def registry
    @registry ||= JobRegistry.new(logger: Logger.new(File::NULL))
  end

  def factory
    @factory ||= TurnEngineFactory.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: SPAWN_SESSION_ID),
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
    @tool ||= Tools::AgentSpawnTool.new(main_job.turn_engine, logger: Logger.new(File::NULL))
  end

  def run_tool(args)
    tool.execute(args)
  end

  describe 'the handle' do
    it 'starts a conversable sub_agent job and returns its handle at once' do
      main = main_job
      allow(main.turn_engine.client).to receive(:chat)

      answer = run_tool('instruction' => 'find the parser')

      peer = registry.job(1)
      expect(peer.kind).to eq(:sub_agent)
      expect(peer.requested_by).to equal(main)
      expect(answer).to include("job ##{peer.id} started")
      expect(answer).to include('do not wait')
    end

    # The one thing that separates spawn from explore: the launch capability,
    # read by the lifecycle as closes_on_done? - a false means the :done keeps
    # the job open.
    it 'launches on the stays-open capability, not a one-off' do
      main_job
      allow(main_job.turn_engine.client).to receive(:chat)

      run_tool('instruction' => 'x')

      peer = registry.job(1)
      expect(peer.launch).to eq(:spawn)
      expect(peer.closes_on_done?).to be false
    end

    # The instruction rides on the JOB as its mission: the roster and agent.list
    # name the ask after the tool-call that carried it is gone from the chain.
    it 'records the instruction as the peer job mission' do
      main_job
      allow(main_job.turn_engine.client).to receive(:chat)

      run_tool('instruction' => 'find the parser')

      expect(registry.job(1).mission).to eq('find the parser')
    end

    it 'refuses an empty instruction' do
      expect(run_tool('instruction' => '  ')).to eq('error: agent.spawn needs an instruction')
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

  # The lifetime that is the whole point: after the first answer the job is NOT
  # finished and its worker thread is still live, so it can take another round.
  # The answer still reaches the asking job as a peer message (deliver != close).
  describe 'the peer stays open after its first answer' do
    def spawn_with_peer
      main = main_job
      main.mark_running
      allow(main.turn_engine.client).to receive(:chat)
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
      [main, peer]
    end

    # Drain the registry inbox (the only writer of job buffers/records) until
    # the peer's round has delivered into the asking job. pending_peer_deliveries
    # is a plain count read, so it is safe to poll from this thread.
    def wait_until_delivered(main)
      deadline = Time.now + 5
      while main.pending_peer_deliveries.zero? && Time.now < deadline
        registry.tick
      end
    end

    it 'delivers the answer to the asking job yet does NOT finish the peer' do
      main, peer = spawn_with_peer
      wait_until_delivered(main)

      # The answer traveled (the asking job now holds an unread peer delivery) -
      # the delivery path itself is pinned in agent_explore_tool_spec/job_spec.
      expect(main.pending_peer_deliveries).to be_positive
      # The defining assertion: a :spawn :done delivers but never closes.
      expect(peer.finished?).to be false
      expect(peer.closes_on_done?).to be false
    end

    it 'keeps the peer worker alive so it can take a follow-up round' do
      main, peer = spawn_with_peer
      wait_until_delivered(main)
      expect(peer.worker.alive?).to be true
    end
  end

  # The ask names a TYPE on the job, not a flag: the type picks the peer's manifest row
  # and the grants it inherits. Without the ask the peer stays read-only.
  describe 'the write flag' do
    def spawn_with(args)
      seen = :unset
      allow(registry).to receive(:spawn_job) do |kind:, requester:, launch:, type:,
                                               mission: nil, &_task|
        seen = type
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
      expect(answer).to include('writer peer')
    end

    it 'names no type and leaves the ask read-only when the flag is absent' do
      seen, answer = spawn_with('instruction' => 'read the parser')

      expect(seen).to be_nil
      expect(registry.job(1).type).to be_nil
      expect(answer).to include('read-only sub-agent')
    end
  end
end
