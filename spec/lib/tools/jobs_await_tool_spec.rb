# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'job_registry'
require 'harness'
require 'harness_factory'
require 'file_list'
require 'session_locator'
require 'system_settings'
require 'tools/jobs_await_tool'

# jobs.await (issue #773): the in-turn rung of the wait ladder. The spec drives
# the tool on its own thread over a real registry, with the main job's worker
# STOPPED (the factory attaches one; its idle loop would race the spec thread
# for the staged window) - the unit-test stance: the spec thread plays the
# admitter. Deliveries are posted straight onto the main job's queue, the same
# events a finished peer would leave there.
AWAIT_SESSION_ID = 'cccccccc-0000-0000-0000-000000000000'

RSpec.describe Tools::JobsAwaitTool do
  let(:workdir) { Dir.mktmpdir('await-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

  def registry
    @registry ||= JobRegistry.new(logger: Logger.new(File::NULL))
  end

  def factory
    @factory ||= HarnessFactory.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: AWAIT_SESSION_ID),
      settings: SystemSettings.from_options(
        system_file: Harness::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536),
      file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
      logger: Logger.new(File::NULL),
      system_saver: nil)
  end

  def main_job
    registry.job_factory = factory
    @main_job ||= begin
      job = factory.add_harness_job(kind: :main)
      # The factory ATTACHES a live worker (HarnessFactory#attach); its idle
      # loop would race the spec thread for the staged window's ownership.
      # Stopped, the spec thread admits - the unit-test stance of this file.
      job.worker&.stop
      job
    end
  end

  # A sub_agent job of the main one with NO worker of its own: it exists, it
  # has an id, its deliveries reach main - and it never runs a round, so only
  # the spec decides when (or whether) something is delivered.
  def peer
    @peer ||= factory.add_harness_job(
      kind: :sub_agent, requested_by: main_job, launch: :spawn)
  end

  def tool
    @tool ||= Tools::JobsAwaitTool.new(main_job.harness, logger: Logger.new(File::NULL))
  end

  describe 'the contract' do
    it 'is jobs.await, waits for one job, and tells the ladder apart' do
      expect(tool.name).to eq('jobs.await')
      expect(tool.namespace).to eq('jobs')
      expect(tool.parameters[:required]).to eq(['job_id'])
      expect(tool.description).to include('Blocks the calling worker')
      expect(tool.description).to include('end the turn')
    end
  end

  describe 'the result' do
    it 'claims a delivery that already arrived, and consumes it' do
      peer.deliver_to_requester('the answer')

      out = tool.execute('job_id' => peer.id)

      expect(out).to eq("job ##{peer.id} delivered: the answer")
      # Consumed: the turn's next request boundary must not read it twice.
      expect(main_job.pending_peer_deliveries).to eq(0)
      expect(main_job.take_held_notes).to eq([])
    end

    it 'says so when the job delivered no value at all' do
      peer.deliver_to_requester(nil)

      expect(tool.execute('job_id' => peer.id)).to eq("job ##{peer.id} delivered: (no value)")
    end

    it 'waits for a delivery that arrives after the call' do
      Thread.new do
        sleep 0.2
        peer.deliver_to_requester('late answer')
      end

      out = tool.execute('job_id' => peer.id, 'timeout' => 5)

      expect(out).to include("job ##{peer.id} delivered after")
      expect(out).to include('late answer')
    end

    it 'ignores a delivery from another job and times out honestly' do
      other = factory.add_harness_job(
        kind: :sub_agent, requested_by: main_job, launch: :spawn)
      peer.deliver_to_requester('peer answer')

      out = tool.execute('job_id' => other.id, 'timeout' => 0.2)

      expect(out).to include("error: job ##{other.id} did not deliver within 0.2s")
      expect(out).to include('a late delivery still arrives as a peer message')
      # The other job's delivery stayed staged for the normal claim points.
      expect(tool.execute('job_id' => peer.id)).to include('peer answer')
    end

    it 'notes the cap when an over-cap wait clamped but still delivered' do
      Thread.new do
        sleep 0.2
        peer.deliver_to_requester('answer')
      end

      out = tool.execute('job_id' => peer.id, 'timeout' => 600)

      expect(out).to include("job ##{peer.id} delivered after")
      expect(out).to include('(requested 600s, capped at 300s)')
    end
  end

  describe 'refusals' do
    it 'refuses a job id that is not an integer' do
      expect(tool.execute('job_id' => '5'))
        .to eq('error: job_id must be a non-negative integer')
      expect(tool.execute('job_id' => -1)).to eq('error: job_id must be a non-negative integer')
      expect(tool.execute({}))
        .to eq('error: job_id must be a non-negative integer')
    end

    it 'refuses a timeout that is not a positive number' do
      expect(tool.execute('job_id' => 1, 'timeout' => 'soon'))
        .to eq('error: timeout must be a positive number')
      expect(tool.execute('job_id' => 1, 'timeout' => 0))
        .to eq('error: timeout must be a positive number')
    end

    it 'refuses to await the job itself' do
      expect(tool.execute('job_id' => main_job.id)).to eq('error: a job cannot await itself')
    end

    it 'refuses an unknown job' do
      expect(tool.execute('job_id' => 999))
        .to eq('error: job #999 is not known to this run')
    end

    it 'refuses a job that delivers to someone else' do
      orphan = factory.add_harness_job(kind: :sub_agent, requested_by: nil)
      expect(tool.execute('job_id' => orphan.id))
        .to eq("error: job ##{orphan.id} has no requester - its delivery reaches nobody")

      parent = factory.add_harness_job(kind: :sub_agent, requested_by: nil)
      child = factory.add_harness_job(
        kind: :sub_agent, requested_by: parent, launch: :spawn)
      expect(tool.execute('job_id' => child.id))
        .to eq("error: job ##{child.id} delivers to job ##{parent.id}, not to you")
    end
  end

  describe 'the abort path' do
    it 'unwinds when the turn is stopped mid-wait' do
      thread = Thread.new { tool.execute('job_id' => peer.id, 'timeout' => 30) }
      # The raise kills the thread with an exception: the spec's own thread,
      # not a worker - keep Ruby from printing the designed unwind as noise.
      thread.report_on_exception = false
      sleep 0.1
      # Thread#raise re-raises into the caller too (measured, see Worker#signal_thread):
      # the spec absorbs its own copy the way the abort path does.
      begin
        thread.raise(Worker::StopSignal)
      rescue Worker::StopSignal
        nil
      end
      expect { thread.join }.to raise_error(Worker::StopSignal)
    end
  end
end