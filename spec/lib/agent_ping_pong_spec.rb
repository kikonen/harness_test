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
require 'tools/agent_spawn_tool'
require 'tools/agent_list_tool'
require 'tools/agent_send_tool'
require 'tools/agent_close_tool'

# Issue #286 Step B: the ping-pong round trip end to end. Each tool has its own
# unit spec; this scenario ties Increments 2-5 together over REAL jobs, workers
# and relay rounds - one conversable peer answering a parent, being found, messaged
# again, and closed - so the pieces are proven to compose, not just to work alone.
# The parent worker is stopped so its held peer-deliveries stay countable; the
# peer worker stays alive so it can take a :relay round for the follow-up.
PING_PONG_SESSION_ID = 'f1f1f1f1-0000-0000-0000-000000000000'

RSpec.describe 'the agent ping-pong round trip (issue #286 Step B)' do
  let(:workdir) { Dir.mktmpdir('ping-pong-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

  let(:logger) { Logger.new(File::NULL) }

  def registry
    @registry ||= JobRegistry.new(logger:)
  end

  def factory
    @factory ||= TurnEngineFactory.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: PING_PONG_SESSION_ID),
      settings: SystemSettings.from_options(
        system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536),
      file_list: FileList.new([], workdir: workdir, logger:),
      logger:,
      system_saver: nil)
  end

  def main_job
    registry.job_factory = factory
    @main_job ||= factory.add_turn_engine_job(kind: :main)
  end

  def spawn_tool(main) = Tools::AgentSpawnTool.new(main.turn_engine, logger:)
  def list_tool(main)  = Tools::AgentListTool.new(main.turn_engine, logger:)
  def send_tool(main)  = Tools::AgentSendTool.new(main.turn_engine, logger:)
  def close_tool(main) = Tools::AgentCloseTool.new(main.turn_engine, logger:)

  # Drain the registry inbox (its :done routing is what delivers a peer answer
  # into the asking job) until the parent holds `count` unread peer deliveries.
  # pending_peer_deliveries is a plain count, safe to poll from this thread.
  def wait_until_deliveries(main, count)
    deadline = Time.now + 5
    while main.pending_peer_deliveries < count && Time.now < deadline
      registry.tick
    end
  end

  # Start a real conversable peer through agent.spawn, but stub the peer's
  # chat BEFORE its task runs so each round answers deterministically
  # (first = the spawn task's answer, second = the follow-up relay answer).
  def spawn_open_peer(main)
    peer = nil
    allow(registry).to receive(:spawn_job) do |kind:, requester:, launch:, type:,
                                             mission: nil, &task|
      peer = factory.add_turn_engine_job(
        kind:, requested_by: requester, launch:, type:, mission:)
      allow(peer.turn_engine.client).to receive(:chat).and_return(
        { choices: [{ message: { content: 'round one', reasoning: nil, tool_calls: nil } }] },
        { choices: [{ message: { content: 'round two', reasoning: nil, tool_calls: nil } }] }
      )
      # The job rides the call, as spawn_job itself does (issue #825).
      peer.worker.submit_block(kind: :task, block: -> { task.call(peer) })
      peer
    end
    spawn_tool(main).execute('instruction' => 'find the parser')
    peer
  end

  it 'spawn answers, list finds it, send re-answers, close ends it' do
    main = main_job
    main.worker.stop   # keep the parent's held peer deliveries unconsumed
    main.mark_running

    # 2) spawn: the peer answers once and stays open (deliver != close).
    peer = spawn_open_peer(main)
    wait_until_deliveries(main, 1)
    expect(peer.finished?).to be false
    expect(peer.closes_on_done?).to be false

    # 3) list: the parent finds its own open peer.
    roster = list_tool(main).execute({})
    expect(roster).to include("job ##{peer.id}")
    expect(roster).to include('conversable')
    # The mission the spawn carried is still nameable here, after the round ran.
    expect(roster).to include('mission=find the parser')

    # 4) send: the live peer takes a :relay round and a second answer comes back;
    #    the peer is still open (a follow-up did not close it).
    send_tool(main).execute('to' => peer.id, 'text' => 'now run the tests')
    wait_until_deliveries(main, 2)
    expect(peer.finished?).to be false
    expect(peer.worker.alive?).to be true

    # 5) close: the parent posts the close; the MAIN drain finishes + retires it,
    #    so the peer is finished and the nil close arrives as the parent's third
    #    delivery. Drain until the close is applied.
    answer = close_tool(main).execute('to' => peer.id)
    expect(answer).to include("closing job ##{peer.id}")
    deadline = Time.now + 5
    while !peer.finished? && Time.now < deadline
      registry.tick
    end
    expect(peer.finished?).to be true
    wait_until_deliveries(main, 3)
  end

  it 'the follow-up reaches the SAME peer, not a second one' do
    main = main_job
    main.worker.stop
    main.mark_running

    peer = spawn_open_peer(main)
    wait_until_deliveries(main, 1)

    send_tool(main).execute('to' => peer.id, 'text' => 'again')
    wait_until_deliveries(main, 2)

    # Only one child exists on the run, and it is the one the parent started.
    children = registry.jobs.select { |j| j.requester_id == main.id }
    expect(children.map(&:id)).to eq([peer.id])
    expect(children.size).to eq(1)
  end
end
