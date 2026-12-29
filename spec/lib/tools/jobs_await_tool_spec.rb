# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'job_registry'
require 'turn_engine'
require 'turn_engine_factory'
require 'file_list'
require 'session_locator'
require 'system_settings'
require 'tools/jobs_await_tool'

# jobs.await (issue #773): the in-turn rung of the wait ladder. The spec drives
# the tool on its own thread over a real registry, with the main job's worker
# STOPPED (the factory attaches one; its idle loop would race the spec thread
# for the staged window) - the unit-test stance: the spec thread plays the
# admitter. Deliveries are posted straight onto the main job's queue, the same
# events a finished peer would leave there. One describe covers a SET of ids:
# any-winner, every-job, partial and dropped-job shapes.
AWAIT_SESSION_ID = 'cccccccc-0000-0000-0000-000000000000'

RSpec.describe Tools::JobsAwaitTool do
  let(:workdir) { Dir.mktmpdir('await-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

  def registry
    @registry ||= JobRegistry.new(logger: Logger.new(File::NULL))
  end

  def factory
    @factory ||= TurnEngineFactory.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: AWAIT_SESSION_ID),
      settings: SystemSettings.from_options(
        system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536),
      file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
      logger: Logger.new(File::NULL),
      system_saver: nil)
  end

  def main_job
    registry.job_factory = factory
    @main_job ||= begin
      job = factory.add_turn_engine_job(kind: :main)
      # The factory ATTACHES a live worker (TurnEngineFactory#attach); its idle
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
    @peer ||= factory.add_turn_engine_job(
      kind: :sub_agent, requested_by: main_job, launch: :spawn)
  end

  # A second peer of the main one, for the set examples.
  def other_peer
    @other_peer ||= factory.add_turn_engine_job(
      kind: :sub_agent, requested_by: main_job, launch: :spawn)
  end

  def tool
    @tool ||= Tools::JobsAwaitTool.new(main_job.turn_engine, logger: Logger.new(File::NULL))
  end

  # issue #885: actions fire from INSIDE the tool's wait - await_deliveries
  # calls dead_split on every poll, so each map entry lands while the wait is
  # live on any load, where a Thread { sleep } raced the deadline. A delivery
  # for a "delivered after" expectation sits on poll 2, so the first
  # admit_next has blocked a full poll before it lands.
  def fire_on_poll(actions)
    delivery = main_job.delivery
    real     = delivery.method(:dead_split)
    calls    = 0
    allow(delivery).to receive(:dead_split) do |missing|
      calls += 1
      Array(actions[calls]).each(&:call)
      real.call(missing)
    end
  end

  describe 'the contract' do
    it 'is jobs.await, waits for one job or a set, and tells the ladder apart' do
      expect(tool.name).to eq('jobs.await')
      expect(tool.namespace).to eq('jobs')
      expect(tool.parameters[:required]).to eq(['job_id'])
      expect(tool.description).to include('Blocks the calling worker')
      expect(tool.description).to include('end the turn')
      branches = tool.parameters[:properties][:job_id][:anyOf]
      expect(branches.map { |branch| branch[:type] }).to eq(%w[integer array])
      expect(tool.parameters[:properties][:all][:type]).to eq('boolean')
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
      fire_on_poll(2 => -> { peer.deliver_to_requester('late answer') })

      out = tool.execute('job_id' => peer.id, 'timeout' => 5)

      expect(out).to include("job ##{peer.id} delivered after")
      expect(out).to include('late answer')
    end

    it 'ignores a delivery from another job and times out honestly' do
      other = factory.add_turn_engine_job(
        kind: :sub_agent, requested_by: main_job, launch: :spawn)
      peer.deliver_to_requester('peer answer')

      out = tool.execute('job_id' => other.id, 'timeout' => 0.2)

      expect(out).to include("error: job ##{other.id} did not deliver within 0.2s")
      expect(out).to include('a late delivery still arrives as a peer message')
      # The other job's delivery stayed staged for the normal claim points.
      expect(tool.execute('job_id' => peer.id)).to include('peer answer')
    end

    it 'notes the cap when an over-cap wait clamped but still delivered' do
      fire_on_poll(2 => -> { peer.deliver_to_requester('answer') })

      out = tool.execute('job_id' => peer.id, 'timeout' => 600)

      expect(out).to include("job ##{peer.id} delivered after")
      expect(out).to include('(requested 600s, capped at 300s)')
    end
  end

  describe 'a set of jobs' do
    it 'returns the FIRST delivery among the set, whatever the id order' do
      peer.deliver_to_requester('first answer')
      other_peer.deliver_to_requester('second answer')

      out = tool.execute('job_id' => [other_peer.id, peer.id], 'timeout' => 1)

      expect(out).to eq("job ##{peer.id} delivered: first answer")
      # The loser stays staged for the turn's next request boundary.
      expect(main_job.take_held_notes).to eq(
        [["Message from another agent (job ##{other_peer.id}): second answer", :peer]]
      )
    end

    it 'waits for any one job of the set to deliver late' do
      fire_on_poll(2 => -> { other_peer.deliver_to_requester('late answer') })

      out = tool.execute('job_id' => [peer.id, other_peer.id], 'timeout' => 5)

      expect(out).to include("job ##{other_peer.id} delivered after")
      expect(out).to include('late answer')
      expect(main_job.take_held_notes).to eq([])
    end

    it 'says none of the set delivered when the wait passes' do
      out = tool.execute('job_id' => [peer.id, other_peer.id], 'timeout' => 0.2)

      expect(out).to eq(
        "error: none of jobs ##{peer.id}, ##{other_peer.id} delivered within " \
        '0.2s - a late delivery still arrives as a peer message'
      )
    end

    it 'waits for EVERY job when all is true, one delivery each' do
      fire_on_poll(
        1 => [
          -> { peer.deliver_to_requester('first answer') },
          -> { other_peer.deliver_to_requester('second answer') }
        ]
      )

      out = tool.execute(
        'job_id' => [peer.id, other_peer.id], 'all' => true, 'timeout' => 5)

      expect(out).to eq(
        "all 2 jobs delivered:\n" \
        "##{peer.id}: first answer\n" \
        "##{other_peer.id}: second answer"
      )
      expect(main_job.take_held_notes).to eq([])
    end

    it 'names the job that stayed silent when an all-wait times out' do
      peer.deliver_to_requester('first answer')

      out = tool.execute(
        'job_id' => [peer.id, other_peer.id], 'all' => true, 'timeout' => 0.2)

      expect(out).to eq(
        "error: job ##{other_peer.id} did not deliver within 0.2s " \
        "(1 of 2 delivered):\n" \
        "##{peer.id}: first answer\n" \
        "a late delivery still arrives as a peer message"
      )
      # The delivery that DID arrive is claimed - never read a second time.
      expect(main_job.take_held_notes).to eq([])
    end

    it 'answers a job the registry already dropped, from its held delivery' do
      peer.deliver_to_requester('last words')
      registry.remove_job(peer)

      out = tool.execute('job_id' => [peer.id, other_peer.id], 'timeout' => 0.2)

      expect(out).to eq("job ##{peer.id} delivered: last words")
    end

    it 'takes a set with a repeated id once, and keeps the single shape' do
      peer.deliver_to_requester('the answer')

      expect(tool.execute('job_id' => [peer.id, peer.id]))
        .to eq("job ##{peer.id} delivered: the answer")
    end

    it 'keeps the single-job shape when all is set on one id' do
      peer.deliver_to_requester('the answer')

      expect(tool.execute('job_id' => peer.id, 'all' => true))
        .to eq("job ##{peer.id} delivered: the answer")
    end

    it 'notes the cap when an over-cap set wait clamped but delivered' do
      fire_on_poll(2 => -> { other_peer.deliver_to_requester('answer') })

      out = tool.execute('job_id' => [peer.id, other_peer.id], 'timeout' => 600)

      expect(out).to include("job ##{other_peer.id} delivered after")
      expect(out).to include('(requested 600s, capped at 300s)')
    end
  end

  # A job the registry DROPS with nothing staged can never deliver: the wait
  # names it and returns instead of sitting out the deadline. (The common
  # deaths already deliver: an errored round ends in a :done the requester
  # receives, a close finishes with a delivery.)
  describe 'a job gone from the run' do
    it 'stops waiting and says so when a single job is removed mid-wait' do
      fire_on_poll(1 => -> { registry.remove_job(peer) })

      out = tool.execute('job_id' => peer.id, 'timeout' => 3)

      expect(out).to eq(
        "error: job ##{peer.id} is gone from the run - a late delivery still " \
        'arrives as a peer message'
      )
    end

    it 'says none of the set delivered when every job is removed mid-wait' do
      fire_on_poll(
        1 => [
          -> { registry.remove_job(peer) },
          -> { registry.remove_job(other_peer) }
        ]
      )

      out = tool.execute('job_id' => [peer.id, other_peer.id], 'timeout' => 3)

      expect(out).to eq(
        "error: none of jobs ##{peer.id}, ##{other_peer.id} delivered: the " \
        'jobs are gone from the run - a late delivery still arrives as a ' \
        'peer message'
      )
    end

    it 'still waits for the live job when one of the set is gone' do
      fire_on_poll(
        1 => -> { registry.remove_job(peer) },
        2 => -> { other_peer.deliver_to_requester('the answer') }
      )

      out = tool.execute('job_id' => [peer.id, other_peer.id], 'timeout' => 5)

      expect(out).to include("job ##{other_peer.id} delivered")
      expect(out).to include('the answer')
    end

    it 'names a gone job in an all-wait instead of timing out' do
      peer.deliver_to_requester('first answer')
      fire_on_poll(1 => -> { registry.remove_job(other_peer) })

      out = tool.execute(
        'job_id' => [peer.id, other_peer.id], 'all' => true, 'timeout' => 3)

      expect(out).to eq(
        "error: job ##{other_peer.id} is gone from the run " \
        "(1 of 2 delivered):\n" \
        "##{peer.id}: first answer\n" \
        "a late delivery still arrives as a peer message"
      )
    end
  end

  # A FINISHED job is a history trail: its result posted at finish, so a
  # finished job either still holds its delivery (claimed here at once) or
  # has already delivered it - and then there is nothing left to wait for,
  # never a redundant timeout. finish is terminal: no round runs on a
  # finished job again.
  describe 'a finished job' do
    it 'claims the still-held delivery of a finished job' do
      peer.finish('the answer')

      expect(tool.execute('job_id' => peer.id, 'timeout' => 1))
        .to eq("job ##{peer.id} delivered: the answer")
    end

    it 'refuses to wait for a finished job whose answer was already claimed' do
      peer.finish('the answer')
      main_job.take_held_notes

      expect(tool.execute('job_id' => peer.id, 'timeout' => 1)).to eq(
        "error: job ##{peer.id} already finished and delivered - nothing is " \
        'left to wait for'
      )
    end

    it 'waits for the live job when one of the set already finished' do
      other_peer.finish('the answer')
      main_job.take_held_notes
      fire_on_poll(2 => -> { peer.deliver_to_requester('late answer') })

      out = tool.execute('job_id' => [other_peer.id, peer.id], 'timeout' => 3)

      expect(out).to include("job ##{peer.id} delivered after")
      expect(out).to include('late answer')
    end

    it 'names a finished job in an all-wait instead of timing out' do
      other_peer.finish('the answer')
      main_job.take_held_notes

      out = tool.execute(
        'job_id' => [peer.id, other_peer.id], 'all' => true, 'timeout' => 1)

      expect(out).to eq(
        "error: job ##{other_peer.id} already finished and delivered " \
        "(0 of 2 delivered):\n" \
        "a late delivery still arrives as a peer message"
      )
    end

    it 'keeps a held delivery when the all-wait names a finished job' do
      other_peer.finish('the answer')
      main_job.take_held_notes
      peer.deliver_to_requester('first answer')

      out = tool.execute(
        'job_id' => [peer.id, other_peer.id], 'all' => true, 'timeout' => 1)

      expect(out).to eq(
        "error: job ##{other_peer.id} already finished and delivered " \
        "(1 of 2 delivered):\n" \
        "##{peer.id}: first answer\n" \
        "a late delivery still arrives as a peer message"
      )
    end

    it 'says the set already finished when every job is a history trail' do
      peer.finish('the answer')
      other_peer.finish('the answer')
      main_job.take_held_notes

      out = tool.execute('job_id' => [peer.id, other_peer.id], 'timeout' => 1)

      expect(out).to eq(
        "error: none of jobs ##{peer.id}, ##{other_peer.id} delivered: the " \
        'jobs already finished and delivered - nothing is left to wait for'
      )
    end

    it 'names the mix when a set is gone and finished together' do
      other_peer.finish('the answer')
      main_job.take_held_notes
      fire_on_poll(1 => -> { registry.remove_job(peer) })

      out = tool.execute('job_id' => [peer.id, other_peer.id], 'timeout' => 2)

      expect(out).to eq(
        "error: none of jobs ##{peer.id}, ##{other_peer.id} delivered: the " \
        'jobs are gone from the run or already finished - nothing is left ' \
        'to wait for'
      )
    end
  end

  describe 'refusals' do
    it 'refuses a job id that is neither an integer nor a list' do
      expect(tool.execute('job_id' => '5'))
        .to eq('error: job_id must be a non-negative integer or a list of them')
      expect(tool.execute('job_id' => -1)).to eq(
        'error: job_id must be a non-negative integer or a list of them'
      )
      expect(tool.execute({})).to eq(
        'error: job_id must be a non-negative integer or a list of them'
      )
    end

    it 'refuses an empty set and a set with a bad member' do
      expect(tool.execute('job_id' => []))
        .to eq('error: job_id must name at least one job')
      expect(tool.execute('job_id' => [peer.id, 'x'])).to eq(
        'error: job_id must be a non-negative integer or a list of them'
      )
      expect(tool.execute('job_id' => [peer.id, -1])).to eq(
        'error: job_id must be a non-negative integer or a list of them'
      )
    end

    it 'refuses an all that is not a boolean' do
      expect(tool.execute('job_id' => peer.id, 'all' => 'yes'))
        .to eq('error: all must be true or false')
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

    it 'refuses a set that includes the job itself' do
      expect(tool.execute('job_id' => [peer.id, main_job.id]))
        .to eq('error: a job cannot await itself')
    end

    it 'refuses an unknown job' do
      expect(tool.execute('job_id' => 999))
        .to eq('error: job #999 is not known to this run')
    end

    it 'refuses a set with an unknown id' do
      expect(tool.execute('job_id' => [peer.id, 999]))
        .to eq('error: job #999 is not known to this run')
    end

    it 'refuses a job that delivers to someone else' do
      orphan = factory.add_turn_engine_job(kind: :sub_agent, requested_by: nil)
      expect(tool.execute('job_id' => orphan.id))
        .to eq("error: job ##{orphan.id} has no requester - its delivery reaches nobody")

      parent = factory.add_turn_engine_job(kind: :sub_agent, requested_by: nil)
      child = factory.add_turn_engine_job(
        kind: :sub_agent, requested_by: parent, launch: :spawn)
      expect(tool.execute('job_id' => child.id))
        .to eq("error: job ##{child.id} delivers to job ##{parent.id}, not to you")
    end

    it 'refuses a set with a job that delivers to someone else' do
      parent = factory.add_turn_engine_job(kind: :sub_agent, requested_by: nil)
      child = factory.add_turn_engine_job(
        kind: :sub_agent, requested_by: parent, launch: :spawn)
      expect(tool.execute('job_id' => [peer.id, child.id]))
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
