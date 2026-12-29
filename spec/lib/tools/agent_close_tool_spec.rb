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
require 'tools/agent_close_tool'
require 'tools/agent_send_tool'

# agent.close (issue #286 Step B, Increment 5): the parent closes a conversable
# peer it started. A :spawn peer stays open by design, so this is the verb that
# ends it. It posts a :close event; the MAIN drain (JobRegistry#record) finishes
# the peer and RETIRES it (finish mutates @jobs, retire ends another thread -
# both main-only), so a later send cannot re-open it. Parent-only: you can only
# close a job you started.
CLOSE_SESSION_ID = 'e0e0e0e0-0000-0000-0000-000000000000'

RSpec.describe Tools::AgentCloseTool do
  let(:workdir) { Dir.mktmpdir('close-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

  def registry
    @registry ||= JobRegistry.new(logger: Logger.new(File::NULL))
  end

  def factory
    @factory ||= TurnEngineFactory.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: CLOSE_SESSION_ID),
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
    @tool ||= Tools::AgentCloseTool.new(main_job.turn_engine, logger: Logger.new(File::NULL))
  end

  # agent.close posts a :close event; the MAIN drain (JobRegistry#record) applies
  # finish + retire. Tick the inbox until the peer is closed, then return.
  def drain_close(peer)
    deadline = Time.now + 5
    while !peer.finished? && Time.now < deadline
      registry.tick
    end
    peer
  end

  describe 'the guard' do
    it 'refuses a job the registry does not retain' do
      main_job
      expect(tool.execute('to' => 99)).to include('no job #99 is retained')
    end

    # Parent-only: a job started by a different parent is not one you may close.
    it 'refuses a job that is not this job peer' do
      main_job
      other_parent = registry.add_job(kind: :main)
      not_mine = registry.add_job(kind: :sub_agent, requested_by: other_parent, launch: :spawn)

      expect(tool.execute('to' => not_mine.id)).to include('not your peer')
      # Refused: the peer stays open (the close never ran).
      expect(not_mine.finished?).to be false
    end

    it 'refuses when the run gave this agent no registry' do
      main = main_job
      main.turn_engine.registry = nil

      expect(tool.execute('to' => 1)).to include('no registry')
    end
  end

  describe 'closing a peer' do
    it 'finishes the peer and hands the requester the nil close' do
      main = main_job
      peer = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)

      answer = tool.execute('to' => peer.id)
      drain_close(peer)

      expect(answer).to include("closing job ##{peer.id}")
      expect(peer.finished?).to be true
      # The close is a delivery like any answer: the parent gets one (payload nil).
      expect(main.pending_peer_deliveries).to eq(1)
      expect(main.take_value(0)).to be_nil
    end

    # The point of retiring (not just finishing): the worker is released at once,
    # so a later send to the closed peer cannot re-open it.
    it 'retires the worker so a later send cannot re-open the peer' do
      main_job
      peer = registry.add_job(kind: :sub_agent, requested_by: main_job, launch: :spawn)
      peer.worker = registry.worker_for(peer) # a live worker a send would otherwise reopen

      tool.execute('to' => peer.id)
      drain_close(peer)
      expect(peer.worker).to be_nil

      Tools::AgentSendTool.new(main_job.turn_engine, logger: Logger.new(File::NULL))
        .execute('to' => peer.id, 'text' => 'still there?')
      registry.tick
      expect(peer.finished?).to be true
      expect(peer.running?).to be false
    end

    # Accepts the id with a leading # as the agent wrote it in a handle.
    it 'tolerates a #id the way agent.list reports it' do
      main_job
      peer = registry.add_job(kind: :sub_agent, requested_by: main_job, launch: :spawn)

      expect(tool.execute('to' => "##{peer.id}")).to include("closing job ##{peer.id}")
      drain_close(peer)
      expect(peer.finished?).to be true
    end

    # The lifetime is explicit-close-only: a closed peer is finished, not open.
    it 'a closed peer is finished, not still open' do
      main_job
      peer = registry.add_job(kind: :sub_agent, requested_by: main_job, launch: :spawn)
      expect(peer.closes_on_done?).to be false # it was a stays-open peer

      tool.execute('to' => peer.id)
      drain_close(peer)

      expect(peer.finished?).to be true
    end

    # The close ends the worker thread but does NOT retire the peer: a closed peer
    # the roster still keeps (under the cap) holds its engine until trim, so
    # /jobs history can still read its model/reasoning/context. Releasing the
    # engine at close left the latest closed entry showing blank cells. (issue #618)
    it 'keeps a retained closed peer turn_engine so its stats stay readable' do
      main = main_job
      peer = factory.add_turn_engine_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      expect(peer.turn_engine).not_to be_nil # a real TurnEngine-backed peer

      tool.execute('to' => peer.id)
      drain_close(peer)

      expect(peer.finished?).to be true
      expect(peer.worker).to be_nil       # thread ended at once
      expect(peer.turn_engine).not_to be_nil  # kept until trim, where history snapshots it
    end
  end
end
