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
require 'tools/agent_send_tool'

# agent.send (issue #286 Step B, Increment 4): the chat half. It posts a delivery
# on a peer THIS job started; the peer's live worker turns it into a :relay round
# and the answer routes back to this job (the stays-open :done routing already
# wired in Increment 2). Parent-only: you cannot message a job you did not start.
SEND_SESSION_ID = 'dddddddd-0000-0000-0000-000000000000'

RSpec.describe Tools::AgentSendTool do
  let(:workdir) { Dir.mktmpdir('send-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

  def registry
    @registry ||= JobRegistry.new(logger: Logger.new(File::NULL))
  end

  def factory
    @factory ||= TurnEngineFactory.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: SEND_SESSION_ID),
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
    @tool ||= Tools::AgentSendTool.new(main_job.turn_engine, logger: Logger.new(File::NULL))
  end

  describe 'the guard' do
    it 'refuses an empty message' do
      expect(tool.execute('to' => 1, 'text' => '  ')).to eq('error: agent.send needs text')
    end

    it 'refuses a job the registry does not retain' do
      main_job
      expect(tool.execute('to' => 99, 'text' => 'hi')).to include('no job #99 is retained')
    end

    # Parent-only: a job started by a different parent is not a peer you may message.
    it 'refuses a job that is not this job peer' do
      main_job
      other_parent = registry.add_job(kind: :main)
      not_mine = registry.add_job(kind: :sub_agent, requested_by: other_parent, launch: :spawn)

      expect(tool.execute('to' => not_mine.id, 'text' => 'hi'))
        .to include('not your peer')
      expect(not_mine.pending_peer_deliveries).to eq(0)
    end

    # A closed (:close) or one-off (:explore) peer is finished: it has no live
    # worker to answer, and a delivery onto its queue would strand it as an
    # un-trimmable live peer. Reject it instead of promising a reply that never
    # arrives - this is why the guard is independent of whether agent.list shows it.
    it 'refuses a peer that has already finished (a closed or one-off job)' do
      main_job
      peer = registry.add_job(kind: :sub_agent, requested_by: main_job, launch: :spawn)
      peer.finish('done')

      expect(tool.execute('to' => peer.id, 'text' => 'hi')).to include('is closed')
      expect(peer.pending_peer_deliveries).to eq(0)
    end

    it 'refuses when the run gave this agent no registry' do
      main = main_job
      main.turn_engine.registry = nil

      expect(tool.execute('to' => 1, 'text' => 'hi')).to include('no registry')
    end
  end

  describe 'posting the message' do
    it 'delivers onto the peer queue and returns at once' do
      main_job
      peer = registry.add_job(kind: :sub_agent, requested_by: main_job, launch: :spawn)

      answer = tool.execute('to' => peer.id, 'text' => 'now check the tests')

      expect(answer).to include("queued for job ##{peer.id}")
      expect(peer.pending_peer_deliveries).to eq(1)
    end

    # Accepts the id with a leading # as the agent wrote it in a handle.
    it 'tolerates a #id the way agent.list reports it' do
      main_job
      peer = registry.add_job(kind: :sub_agent, requested_by: main_job, launch: :spawn)

      expect(tool.execute('to' => "##{peer.id}", 'text' => 'x'))
        .to include("queued for job ##{peer.id}")
    end
  end

  # The whole point: send reaches the open peer, its worker answers as a :relay
  # round, and the reply comes back to the asking job - a real round trip.
  describe 'the reply comes back to the sender' do
    it 'the peer answers and its reply is delivered to this job' do
      main = main_job
      # A stopped parent worker keeps the parent's delivery count stable (nothing
      # consumes it) so the test can observe the reply arriving.
      main.worker.stop
      peer = factory.add_turn_engine_job(kind: :sub_agent, requested_by: main, launch: :spawn)

      # The peer's answer to the follow-up: a plain content reply, no tool calls.
      allow(peer.turn_engine.client).to receive(:chat).and_return(
        { choices: [{ message: { content: 'tests pass', reasoning: nil, tool_calls: nil } }] }
      )

      tool.execute('to' => peer.id, 'text' => 'run the tests please')

      deadline = Time.now + 5
      while main.pending_peer_deliveries.zero? && Time.now < deadline
        registry.tick
      end

      # The reply came back to the parent, and the parent still has the peer open.
      expect(main.pending_peer_deliveries).to be_positive
      expect(peer.finished?).to be false
      expect(peer.worker.alive?).to be true
    end
  end
  # C: agent.send must record THIS send as the ask, so the peer's answer arrives
  # labelled with the message it answers, not the original spawn instruction.
  describe 'labelling the follow-up answer (issue #677)' do
    it 'labels the peer reply with the send, not the earlier ask' do
      main = main_job
      main.worker.stop
      peer = factory.add_turn_engine_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      main.note_asked(peer.id, 'read the parser at spawn time')

      allow(peer.turn_engine.client).to receive(:chat).and_return(
        { choices: [{ message: { content: 'specs pass', reasoning: nil, tool_calls: nil } }] }
      )

      tool.execute('to' => peer.id, 'text' => 'also check the specs')

      deadline = Time.now + 5
      while main.pending_peer_deliveries.zero? && Time.now < deadline
        registry.tick
      end

      # The parent claims the reply as a peer note; its label carries the send it
      # answers, and NOT the spawn-time ask the stale record would have shown.
      note = main.take_held_notes.find { |(_text, kind)| kind == :peer }&.first
      expect(note).to include('answering: also check the specs')
      expect(note).not_to include('read the parser at spawn time')
    end
  end

end
