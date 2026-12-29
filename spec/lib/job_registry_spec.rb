# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'output_buffer'
require 'job'
require 'job_registry'
require 'ui/dialog'
require 'harness_config'

RSpec.describe JobRegistry do
  let(:registry) { JobRegistry.new(logger: Logger.new(File::NULL)) }

  # The minimum engine Worker.run reads: a non-nil engine answers the whole
  # interface it reads off one (#286: full-or-nil), so plain defaults apply.
  def spec_turn_engine
    h = Object.new
    h.define_singleton_method(:output_log) { OutputBuffer.new }
    h.define_singleton_method(:settings) do
      SystemSettings.from_options({ output_palette: 'none' })
    end
    h.define_singleton_method(:logger) { nil }
    h.define_singleton_method(:plan_mode_label) { nil }
    # AgentStats reads these off a job's engine when it snapshots a retired
    # job; this stub carries no source, so each reader yields "".
    h.define_singleton_method(:model_config) { nil }
    h.define_singleton_method(:session) { nil }
    h.define_singleton_method(:session_manager) { nil }
    h
  end

  describe 'the flat list (main turn is job #0)' do
    it 'assigns ids in add order, so a main turn added first is job #0' do
      main = registry.add_job(kind: :main)

      expect(main.id).to eq(0)
      expect(registry.jobs).to eq([main])
      expect(registry.job(0)).to equal(main)
    end

    # Owner decision (2026-11-14): the main turn IS job #0, so the registry has
    # no special case and no privileged slot.
    it 'has no special case for the main job' do
      main = registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: main)

      expect(registry.jobs.map(&:id)).to eq([0, 1])
      expect(registry.job(1)).to equal(child)
      expect(main.buffer).not_to equal(child.buffer)
    end

    it 'refuses a kind outside the list' do
      expect {
        registry.add_job(kind: :ghost)
      }.to raise_error(ArgumentError, /unknown job kind/)
    end

    # #548 A: a resumed registry seeds next_id from the saved system's next_id
    # so its next job never reuses an id already on disk.
    it 'starts numbering at a seeded next_id (#548 A)' do
      resumed = JobRegistry.new(next_id: 3, logger: Logger.new(File::NULL))
      job = resumed.add_job(kind: :main)

      expect(job.id).to eq(3)
      expect(resumed.next_id).to eq(4)
    end

    # #548: a resumed run rebuilds a saved job at its SAVED id so the job's live
    # id matches the jobs/<id>/ dir its files live under; next_id stays ahead.
    it 'rebuilds a saved job at its explicit id and keeps next_id ahead (#548)' do
      resumed = JobRegistry.new(next_id: 0, logger: Logger.new(File::NULL))
      job = resumed.add_job(kind: :main, id: 2)

      expect(job.id).to eq(2)
      expect(resumed.next_id).to eq(3)
      expect(resumed.add_job(kind: :sub_agent).id).to eq(3)
    end
  end

  # issue #286 Step B threading: the job list is shared mutable state - the main
  # drain reads it every tick while a worker thread (agent.spawn) and the main
  # thread write it. It is copy-on-write under @jobs_lock: a writer swaps in a
  # NEW array so a reader iterating a snapshot never sees a half-applied change,
  # and concurrent writers never clobber each other or collide on an id.
  describe 'concurrent writes are copy-on-write under @jobs_lock' do
    it 'leaves a reader snapshot undisturbed by a concurrent add' do
      registry.add_job(kind: :main)
      snapshot = registry.jobs

      8.times.map { Thread.new { registry.add_job(kind: :sub_agent) } }.each(&:join)

      # The snapshot is the OLD array reference: every add copied-on-write, so
      # the captured array still holds only the one job it saw.
      expect(snapshot.size).to eq(1)
      expect(registry.jobs.size).to eq(9)
    end

    it 'never reuses an id and never loses a job under concurrent adds' do
      registry.add_job(kind: :main)
      barrier = Queue.new
      handles = 16.times.map do
        Thread.new do
          barrier.pop
          registry.add_job(kind: :sub_agent).id
        end
      end
      16.times { barrier << :go }
      ids = handles.map(&:value)

      # 16 distinct ids, none of them the main job's 0, and every one retained.
      expect(ids.uniq.size).to eq(16)
      expect(ids).not_to include(0)
      expect(registry.jobs.size).to eq(17)
    end
  end

  describe 'the ONE fan-in queue' do
    it 'is the only place cross-job order is defined' do
      first = registry.add_job(kind: :main)
      second = registry.add_job(kind: :sub_agent, requested_by: first)

      second.push_event(type: :text, origin: :task, content: 'B spoke second')
      first.push_event(type: :text, origin: :task, content: 'A spoke first')

      # Queue order is the order events were pushed, whatever the job id.
      expect(registry.poll(0)[:job]).to eq(second.id)
      expect(registry.poll(0)[:job]).to eq(first.id)
    end

    it 'records each event into the buffer of the job the event names' do
      first = registry.add_job(kind: :main)
      second = registry.add_job(kind: :sub_agent, requested_by: first)

      second.push_event(type: :text, origin: :task, content: 'from the sub-agent')
      first.push_event(type: :text, origin: :turn_engine, content: 'from the main turn')

      registry.tick(0)
      registry.tick(0)

      expect(second.buffer.tail.map(&:content)).to eq(['from the sub-agent'])
      expect(first.buffer.tail.map(&:content)).to eq(['from the main turn'])
    end

    it 'never puts two jobs same-key writes into one cell' do
      first = registry.add_job(kind: :main)
      second = registry.add_job(kind: :command, requested_by: first)

      # mode: :append is what makes the write a live head cell (a stream that
      # grows); the key inside each buffer stays (origin, type).
      first.push_event(
        type: :response, origin: :task, content: 'answer from job 0', mode: :append)
      second.push_event(
        type: :response, origin: :task, content: 'answer from job 1', mode: :append)

      registry.tick(0)
      registry.tick(0)

      expect(first.buffer.cell(:task, :response).content).to eq('answer from job 0')
      expect(second.buffer.cell(:task, :response).content).to eq('answer from job 1')
    end

    # A dropped job cannot be answered or read, so an event naming an unknown
    # job is not recorded into anything.
    it 'ignores an event naming a job it does not retain' do
      kept = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      fg = kept.add_job(kind: :command)
      dropped = kept.add_job(kind: :command, requested_by: fg)
      dropped.finish
      kept.add_job(kind: :command, requested_by: fg).finish

      event = dropped.push_event(type: :text, origin: :task, content: 'orphan')
      expect(kept.record(event)).to be_nil
      expect(dropped.buffer.tail).to be_empty
    end

    it 'poll returns nil on a quiet tick' do
      registry.add_job(kind: :main)

      expect(registry.tick(0)).to be_nil
    end
  end

  # Retention now moves a finished job trimmed past the cap into a bounded,
  # run-only history instead of silently dropping it (issue #618).
  describe 'retention keeps trimmed finished jobs as history (issue #618)' do
    it 'a finished job past the cap leaves @jobs and gains a history record' do
      r = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      fg = r.add_job(kind: :command)
      older = r.add_job(kind: :command, requested_by: fg)
      older.finish(nil)
      r.add_job(kind: :command, requested_by: fg).finish(nil)

      expect(r.job(older.id)).to be_nil
      expect(r.history.map(&:id)).to eq([older.id])
      expect(r.history.first.requester_id).to eq(fg.id)
      expect(r.history.first.kind).to eq(:command)
    end

    # The mission is captured at trim like the stats: the job's engine (and the
    # chain that carried the instruction) is gone once it leaves @jobs.
    it 'a trimmed history record keeps the mission that started the job' do
      r = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      fg = r.add_job(kind: :command)
      older = r.add_job(kind: :sub_agent, requested_by: fg, mission: 'find the parser')
      older.finish(nil)
      r.add_job(kind: :command, requested_by: fg).finish(nil)

      expect(r.job(older.id)).to be_nil
      expect(r.history.first.mission).to eq('find the parser')
    end

    it 'history is bounded at tasks_kept: the oldest entries roll off' do
      r = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      fg = r.add_job(kind: :command)
      Array.new(3) { r.add_job(kind: :command, requested_by: fg).finish(nil) }

      expect(r.history.size).to eq(1)
    end

    # The per-agent stats are read out at trim time, while the engine is still
    # attached - after retire the engine is gone.
    it 'HistoryEntry.from_job captures model/reason/ctx from the turn_engine' do
      model = Struct.new(:active_profile_name, :num_ctx).new('qwen-low', 4096)
      reason = Struct.new(:reasoning_effort_display).new('low')
      session = Object.new
      session.define_singleton_method(:context_used) { { tokens: 120 } }
      turn_engine = Struct.new(:model_config, :session_manager, :session).new(
        model, Struct.new(:param_overrides).new(reason), session)
      job = Struct.new(:id, :kind, :launch, :requester_id, :status, :mission, :turn_engine)
                  .new(5, :sub_agent, :spawn, 0, :finished, 'read the lexer', turn_engine)

      entry = JobRegistry::HistoryEntry.from_job(job, 1)

      expect(entry.id).to eq(5)
      expect(entry.mission).to eq('read the lexer')
      expect(entry.model).to eq('qwen-low')
      expect(entry.reason).to eq('low')
      expect(entry.ctx).to eq('120/4096')
      expect(entry.depth).to eq(1)
    end
    # The trim snapshots the job's bounded replay window into the record, so
    # /replay can still name a trimmed job after the buffer dies with it (#755).
    it 'the trimmed history record keeps a bounded replay tail' do
      r = JobRegistry.new(
        tasks_kept: 1, max_saved: 3, logger: Logger.new(File::NULL))
      fg = r.add_job(kind: :command)
      older = r.add_job(kind: :command, requested_by: fg)
      5.times do |i|
        r.record_report_output(
          type: :text, origin: 'task', content: "l#{i}", job: older)
      end
      older.finish(nil)
      r.add_job(kind: :command, requested_by: fg).finish(nil)

      entry = r.history_entry(older.id)
      expect(entry.replay_tail.map { |h| h[:content] }).to eq(%w[l2 l3 l4])
    end

    it 'history_entry answers nil for an id the run never had' do
      r = JobRegistry.new(logger: Logger.new(File::NULL))

      expect(r.history_entry(42)).to be_nil
    end
  end

  # Increment 3 dissolved the registry executor (registry.run / await_turn):
  # the drain is MainLoop#run_turn. What the registry still owns is handing a
  # job its parked worker - the queue's single reader stays the loop.
  describe '#worker_for (the parked worker, issue #286)' do
    it 'gives the job a live worker ready for a turn' do
      job = registry.add_job(kind: :main, turn_engine: spec_turn_engine)
      worker = registry.worker_for(job)

      expect(worker.job).to equal(job)
      expect(worker.alive?).to be true
      expect(job.worker).to equal(worker)
      worker.stop
      expect(worker.alive?).to be false
    end
  end

  # The registry is the run's job list, so it is the only place allowed to add
  # one: a running job asks for a peer through #spawn_job and never owns a
  # factory of its own (issue #286, agent.explore).
  describe '#spawn_job (a job asking for a peer)' do
    it 'returns nil when the run injected no builder' do
      main = registry.add_job(kind: :main)

      expect(registry.spawn_job(kind: :sub_agent, requester: main) { :work }).to be_nil
    end

    it 'adds the job through the run builder and posts the task on its worker' do
      main = registry.add_job(kind: :main)
      registry.job_factory = double(
        'factory',
        add_turn_engine_job: registry.add_job(kind: :sub_agent, requested_by: main,
                                          turn_engine: spec_turn_engine))
      peer = registry.jobs.last
      # The job the factory hands back must carry a worker: spawn_job posts the
      # round on THAT worker, and a job with none would never read it.
      peer.worker = registry.worker_for(peer)
      ran = []

      spawned = registry.spawn_job(kind: :sub_agent, requester: main) { ran << :work; :work }

      expect(spawned).to equal(peer)
      # The round ran on the PEER's worker, not on the caller's thread.
      deadline = Time.now + 5
      until ran.any? || Time.now > deadline
        sleep 0.01
      end
      expect(ran).to eq([:work])
      # Its :done is on the ONE queue and finishes the peer with the block's value.
      finished = false
      deadline = Time.now + 5
      while !finished && Time.now < deadline
        event = registry.poll(0.1)
        next if event.nil?

        registry.record(event)
        finished = event[:type] == :done && event[:job] == peer.id
      end
      expect(finished).to be true
      expect(peer.finished?).to be true
      expect(main.take_value(0)).to eq(:work)
      peer.worker.stop
    end

    # #825: the posted round can run the instant spawn_job posts it, before the
    # method returns a handle to its caller - so the task takes the job from the
    # post itself, never from a local the caller assigns only after the call.
    it 'hands the task the job it was spawned for' do
      main = registry.add_job(kind: :main)
      registry.job_factory = double(
        'factory',
        add_turn_engine_job: registry.add_job(kind: :sub_agent, requested_by: main,
                                          turn_engine: spec_turn_engine))
      peer = registry.jobs.last
      peer.worker = registry.worker_for(peer)
      seen = []
      # The synchronous stub IS the race window: the block runs inside
      # spawn_job, before it returns.
      allow(peer.worker).to receive(:submit_block) { |block:, **_rest| block.call }

      spawned = registry.spawn_job(
        kind: :sub_agent, requester: main) { |job| seen << job }

      expect(seen).to eq([spawned])
      peer.worker.stop
    end

    # The mission rides to the job through the builder, so a view can name what a
    # peer was asked after the tool-call that carried it is gone from the chain.
    it 'carries the mission to the job it builds' do
      main = registry.add_job(kind: :main)
      factory = Object.new
      allow(factory).to receive(:add_turn_engine_job) do |kind:, requested_by:, launch:, type:,
                                                    mission:|
        job = registry.add_job(kind:, requested_by:, launch:, type:, mission:)
        # A job the factory hands back carries a worker: spawn_job posts the
        # round on it, so a job with none would never read it.
        job.worker = double('worker', submit_block: nil)
        job
      end
      registry.job_factory = factory

      spawned = registry.spawn_job(kind: :sub_agent, requester: main,
                                   mission: 'find the parser') { :work }

      expect(spawned.mission).to eq('find the parser')
    end
  end

  # issue #520 / #608: nesting safety. depth_of reads how deep a job sits, a
  # spawn may not go past the cap, and an ended/removed job cascade-closes the
  # peers it started so no orphan outlives the job that started it.
  describe 'nesting depth and cascade close (issue #520 / #608)' do
    # Drain the ONE inbox until it is quiet: each :close is delivered, and a
    # finishing job cascade-posts a close for the next level, so a few passes
    # settle the whole sub-tree.
    def drain
      while (event = registry.poll(0))
        registry.record(event)
      end
    end

    describe '#depth_of' do
      it 'counts the edges up to the root job (the main job is 0)' do
        main = registry.add_job(kind: :main)
        child = registry.add_job(kind: :sub_agent, requested_by: main)
        grandchild = registry.add_job(kind: :sub_agent, requested_by: child)

        expect(registry.depth_of(main)).to eq(0)
        expect(registry.depth_of(child)).to eq(1)
        expect(registry.depth_of(grandchild)).to eq(2)
      end

      # A dangling parent edge (the ancestor was trimmed) ends the walk, so a
      # saved run whose ancestor is gone does not count phantom depth.
      it 'stops at a missing parent instead of counting phantom depth' do
        orphan = Struct.new(:requester_id).new(999)

        expect(registry.depth_of(orphan)).to eq(0)
      end

      # A malformed parent cycle cannot hang the walk: it is bounded by the cap.
      it 'is bounded on a malformed parent cycle' do
        a = Struct.new(:requester_id).new(1)
        b = Struct.new(:requester_id).new(0)
        allow(registry).to receive(:job) { |id| id.zero? ? a : b }

        expect(registry.depth_of(a)).to be <= JobRegistry::DEFAULT_MAX_SPAWN_DEPTH + 1
      end
    end

    describe '#may_spawn?' do
      # The offer gate: a job is given the agent.* launchers exactly when one more
      # level stays within the cap - the same allowance #spawn_job enforces.
      it 'is true while one more level stays within the cap' do
        main  = registry.add_job(kind: :main)
        child = registry.add_job(kind: :sub_agent, requested_by: main)

        expect(registry.may_spawn?(main)).to be true
        expect(registry.may_spawn?(child)).to be true
      end

      it 'is false at the cap, matching the spawn guard' do
        r     = JobRegistry.new(max_spawn_depth: 1, logger: Logger.new(File::NULL))
        main  = r.add_job(kind: :main)
        child = r.add_job(kind: :sub_agent, requested_by: main)

        expect(r.may_spawn?(main)).to be true   # depth 0 + 1 <= 1
        expect(r.may_spawn?(child)).to be false # depth 1 + 1 >  1
      end
    end

    # The guard lives at the single spawn choke point. Today the tool manifest
    # keeps agent.spawn/explore off every non-main job, so it never fires in a
    # real run; it is the floor for a future peer-to-peer API. (issue #520)
    describe '#spawn_job nesting limit' do
      it 'refuses to spawn deeper than the cap' do
        r = JobRegistry.new(max_spawn_depth: 2, logger: Logger.new(File::NULL))
        r.job_factory = Object.new # non-nil so the guard runs before the factory
        main = r.add_job(kind: :main)
        child = r.add_job(kind: :sub_agent, requested_by: main)
        grandchild = r.add_job(kind: :sub_agent, requested_by: child)

        expect { r.spawn_job(kind: :sub_agent, requester: grandchild) { :work } }
          .to raise_error(JobRegistry::NestingLimitError, /nesting limit/)
      end

      it 'lets a spawn exactly at the cap through the guard' do
        r = JobRegistry.new(max_spawn_depth: 2, logger: Logger.new(File::NULL))
        main = r.add_job(kind: :main)
        child = r.add_job(kind: :sub_agent, requested_by: main)
        factory = Object.new
        allow(factory).to receive(:add_turn_engine_job) do |kind:, requested_by:, launch:, type:,
                                                      mission: nil|
          job = r.add_job(kind:, requested_by:, launch:, type:, mission:)
          job.worker = double('worker', submit_block: nil)
          job
        end
        r.job_factory = factory

        # child is depth 1; +1 == 2 is not past a cap of 2, so it spawns at depth 2.
        spawned = r.spawn_job(kind: :sub_agent, requester: child) { :work }

        expect(spawned).not_to be_nil
        expect(r.depth_of(spawned)).to eq(2)
      end
    end

    # An ended job must not leave its own open peers running: the close cascade
    # closes the child and, through it, the grandchild - nobody cleans up a
    # stuck agent by hand. (issue #608)
    it 'a closed job cascade-closes its whole open sub-tree' do
      main = registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      grandchild = registry.add_job(kind: :sub_agent, requested_by: child, launch: :spawn)

      # Close the child exactly as agent.close does on the drain: post a :close.
      child.push_event(type: :close)
      drain

      expect(child.finished?).to be true
      expect(grandchild.finished?).to be true
    end

    # The close path is the one a queue ask could lose: #record finishes the peer
    # and stops its worker in the SAME step, so an ask posted at finish can die
    # with the thread. The finished chain is written here instead, so a closed
    # peer's conversation is on disk whatever its worker then does (issue #674).
    it "an explicit close writes the closed peer's chain" do
      manager = double('manager', save_job_session: nil)
      allow(manager).to receive(:owner_job=)
      main  = registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      child.attach_turn_engine(double('turn engine', session_manager: manager))

      child.push_event(type: :close)
      drain

      expect(child.finished?).to be true
      expect(manager).to have_received(:save_job_session)
    end

    # The cascade's one exception: the foreground job's round :done ends its
    # TURN, not the job - it reopens for the next prompt - so it must not tear
    # down a conversable (spawn) peer it started the instant that turn ends.
    # Without this guard a spawn peer self-closed and delivered an empty result
    # as soon as the parent turn finished.
    it 'a foreground turn ending does not cascade-close its open spawn peer' do
      main = registry.add_job(kind: :main)
      peer = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      peer.mark_running

      # The peer answers its task round: delivered to the requester, stays open.
      task_done = { type: :done, job: peer.id, result: 'findings', round: :task }
      registry.record(task_done)
      expect(peer.finished?).to be false
      expect(main.take_value(0)).to eq('findings')

      # The PARENT's own turn ends: a foreground job's turn :done ends its TURN,
      # not the job, so main is neither finished nor a cascade - its spawn peer
      # stays open for the next message. (issue #633 follow-up)
      parent_done = { type: :done, job: main.id, result: 'parent reply', round: :submit }
      registry.record(parent_done)
      drain

      expect(main.finished?).to be false
      expect(peer.finished?).to be false
    end

    it 'removing a job cascade-closes the open peers it started' do
      main = registry.add_job(kind: :main)
      parent = registry.add_job(kind: :sub_agent, requested_by: main)
      child = registry.add_job(kind: :sub_agent, requested_by: parent)
      grandchild = registry.add_job(kind: :sub_agent, requested_by: child)

      registry.remove_job(parent)
      drain

      expect(registry.job(parent.id)).to be_nil
      expect(child.finished?).to be true
      expect(grandchild.finished?).to be true
    end
  end

  # Issue #286 Step B: the launch capability decides what a round's :done does.
  # A stays-open peer (agent.spawn, launch: :spawn) answers its requester but is
  # never closed by its own :done - only an explicit close ends it - so it stays
  # a live target for a follow-up. A one-off (launch: :explore or nil) still
  # finishes on its :done.
  describe 'record routes a stays-open job :done without closing it' do
    let(:main) { registry.add_job(kind: :main) }

    it 'delivers the first answer to the requester but leaves the peer open' do
      peer = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      peer.mark_running

      done = { type: :done, origin: :task, content: 'first answer', job: peer.id,
               result: 'first answer', round: :task }
      expect(registry.record(done)).to be_nil

      expect(peer.finished?).to be false
      # The reply is not dropped: it lands in the requester's inbox.
      expect(main.take_value(0)).to eq('first answer')
    end

    it 'still closes a one-off (:explore) job on its task round :done' do
      one_off = registry.add_job(kind: :sub_agent, requested_by: main, launch: :explore)
      one_off.mark_running

      done = { type: :done, origin: :task, content: 'findings', job: one_off.id,
               result: 'findings', round: :task }
      registry.record(done)
      expect(one_off.finished?).to be true
      expect(main.take_value(0)).to eq('findings')
    end

    # A :relay round is an idle peer answering a follow-up: it never closes the
    # job, and a stays-open peer routes its reply back to the requester.
    it 'routes a stays-open relay reply to the requester and stays open' do
      peer = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      peer.mark_running

      relay = { type: :done, origin: :relay, content: 'follow-up', job: peer.id,
                result: 'follow-up', round: :relay }
      expect(registry.record(relay)).to be_nil

      expect(peer.finished?).to be false
      expect(main.take_value(0)).to eq('follow-up')
    end
  end

  # The spinner check reads the ONE inbox, so a job with no waiting event is
  # the quiet case everywhere.
  describe '#inbox_empty?' do
    it 'is true on a quiet inbox' do
      registry.add_job(kind: :main)
      expect(registry.inbox_empty?).to be true
    end

    it 'is false while an event waits' do
      registry.add_job(kind: :main).push_event(type: :text, content: 'line')
      expect(registry.inbox_empty?).to be false
    end
  end

  describe 'foreground' do
    it 'the first job added is the active one' do
      main = registry.add_job(kind: :main)

      expect(registry.foreground).to eq(main.id)
      expect(registry.foreground_job).to equal(main)
      expect(registry.foreground_buffer).to equal(main.buffer)
    end

    it 'switching the foreground job is a question of which head is shown' do
      main = registry.add_job(kind: :main)
      other = registry.add_job(kind: :command, requested_by: main)
      other.buffer.puts(:task, 'background line')
      main.buffer.puts(:task, 'foreground line')

      registry.foreground = other.id

      expect(registry.foreground).to eq(other.id)
      expect(registry.foreground_buffer).to equal(other.buffer)
    end

    # The foreground is remembered as an ID so a resumed run restores it; the
    # buffer itself is not what the session stores.
    it 'stores only the id, so a resumed run can restore which buffer was active' do
      main = registry.add_job(kind: :main)
      other = registry.add_job(kind: :command, requested_by: main)

      registry.foreground = other.id

      resumed = JobRegistry.new(logger: Logger.new(File::NULL))
      resumed.add_job(kind: :main)
      node = resumed.add_job(kind: :command, requested_by: resumed.jobs.first)
      resumed.foreground = node.id

      expect(resumed.foreground).to eq(other.id)
    end

    it 'refuses a foreground switch to a job it does not retain' do
      registry.add_job(kind: :main)

      expect { registry.foreground = 7 }.to raise_error(ArgumentError, /not retained/)
    end
    # #548: a resumed run rebuilds its saved jobs at their saved ids and then
    # sets the foreground explicitly with foreground= (no restore_foreground).
    it 'sets a foreground to a job the run rebuilt at its saved id' do
      resumed = JobRegistry.new(next_id: 3, logger: Logger.new(File::NULL))
      resumed.add_job(kind: :main, id: 2)

      resumed.foreground = 2

      expect(resumed.foreground).to eq(2)
      expect(resumed.foreground_job.id).to eq(2)
    end
  end

  # issue #548: a saved system.json names the ids the system had; a resumed
  # registry has only the ids it added itself. Re-resolution reports which saved
  # ids name a live Job - the rest are dropped jobs whose edges stay dangling.
  describe '#resumable_job_ids (issue #548 edge re-resolution)' do
    let(:resumed) { JobRegistry.new(logger: Logger.new(File::NULL)).tap { |r| r.add_job(kind: :main) } }

    it 'keeps a saved id this registry has and drops one it has not' do
      resumed.add_job(kind: :command)

      saved = [{ id: 0, kind: 'main' }, { id: 1, kind: 'sub_agent' }, { id: 2, kind: 'timed' }]

      expect(resumed.resumable_job_ids(saved)).to eq([0, 1])
    end

    it 'accepts the raw string ids JSON reads back, and bare ids' do
      expect(resumed.resumable_job_ids([{ 'id' => 0 }, { 'id' => 4 }])).to eq([0])
      expect(resumed.resumable_job_ids([0, 4])).to eq([0])
    end

    it 'is empty for a nil or empty saved list' do
      expect(resumed.resumable_job_ids(nil)).to eq([])
      expect(resumed.resumable_job_ids([])).to eq([])
    end

    it 'reports an id a resumed registry lost to retention as not resumable' do
      expect(resumed.resumable_job_ids([{ id: 0 }, { id: 1 }])).to eq([0])
    end
  end

  describe 'main-thread output goes to the FOREGROUND buffer' do
    # The single-writer rule from increment 6, now reading the foreground buffer
    # rather than a run-level one.
    it 'records a main-thread line in the foreground job buffer' do
      main = registry.add_job(kind: :main)
      background = registry.add_job(kind: :command, requested_by: main)
      registry.foreground = background.id

      event = {
        type: :text, origin: :command, content: 'status line', job: background.id }
      registry.record(event)

      expect(background.buffer.tail.map(&:content)).to eq(['status line'])
      expect(main.buffer.tail).to be_empty
    end
  end

  describe 'inbox routing (registry -> job)' do
    it 'routes an answer to the RIGHT job inbox, not a shared one' do
      main = registry.add_job(kind: :main)
      other = registry.add_job(kind: :command, requested_by: main)

      registry.answer(other.id, '3')
      registry.answer(main.id, 'yes')

      expect(other.take_value(0)).to eq('3')
      expect(main.take_value(0)).to eq('yes')
    end

    # A denied background dialog must come back as a VALUE the tool can return
    # to the model - DialogTool#execute blocks on task.request(:dialog, ...), so
    # a bare refusal is not an answer it can act on.
    it 'a denied background dialog comes back as an answer value, not as silence' do
      main = registry.add_job(kind: :main)
      background = registry.add_job(kind: :command, requested_by: main)

      denied = registry.answer(background.id, 'error: dialog denied (background job)')

      expect(denied).to be_a(String)
      expect(background.take_value(0)).to eq(denied)
    end

    # Grant dialogs cannot be denied for a background job because denying them
    # would stop the job from working at all, so the consent path stays live.
    it 'a grant dialog is not denied - the answer reaches the job inbox' do
      main = registry.add_job(kind: :main)
      background = registry.add_job(kind: :command, requested_by: main)

      registry.answer(background.id, 'allow')

      expect(background.take_value(0)).to eq('allow')
    end

    # Owner rule: the queue has no override rule - a note queues behind what
    # already arrived, note or not, and every value comes back in arrival
    # order (latest-wins is not the queue's rule).
    it 'a note queues behind what already arrived, note or not' do
      main = registry.add_job(kind: :main)

      note1 = { type: :note, content: 'first note' }
      note2 = { type: :note, content: 'second note' }
      other = { type: :text, content: 'a non-note event' }

      main.deliver(note1)
      main.deliver(note2)
      expect(main.take_value(0)).to eq(note1)

      main.deliver(other)
      main.deliver(note2)
      expect(main.take_value(0)).to eq(note2)
      expect(main.take_value(0)).to eq(other)
    end

    it 'answers nothing for a job it does not retain' do
      expect(registry.answer(9, 'x')).to be_nil
    end
  end

  describe 'the config value it enforces' do
    # The first consumer wiring: the config value reaches a JobRegistry unchanged,
    # so the config limit IS the retention limit.
    it 'is a config value passed through to a JobRegistry unchanged' do
      config = HarnessConfig.new(output: { tasks_kept: 2 })
      kept = JobRegistry.new(tasks_kept: config.output_tasks_kept, logger: Logger.new(File::NULL))
      fg = kept.add_job(kind: :command)
      3.times { kept.add_job(kind: :command, requested_by: fg).finish }
      fg.finish

      # Measured: the finished foreground job occupies one of the tasks_kept
      # slots, so only the two newest finished jobs survive it (job 1 and job 2
      # were dropped as they became the oldest).
      expect(kept.tasks_kept).to eq(2)
      expect(kept.jobs.map(&:id)).to eq([0, 3])
    end
  end

  describe 'retention (tasks_kept - first consumer of the key)' do
    it 'defaults to nil, so nothing is dropped' do
      expect(JobRegistry.new(logger: Logger.new(File::NULL)).tasks_kept).to be_nil

      3.times { registry.add_job(kind: :command, requested_by: registry.jobs.first) }
      registry.jobs.each(&:finish)

      expect(registry.jobs.size).to eq(3)
    end

    # 0 is the explicit keep-all setting, not "retain nothing".
    it 'treats tasks_kept 0 as keep-all, so nothing is dropped' do
      kept = JobRegistry.new(tasks_kept: 0, logger: Logger.new(File::NULL))
      main = kept.add_job(kind: :main)
      3.times { kept.add_job(kind: :command, requested_by: main) }
      # Snapshot so a drop during #finish cannot skip a job in the iteration.
      kept.jobs.dup.each(&:finish)

      expect(kept.jobs.size).to eq(4)
      expect(kept.history).to be_empty
    end

    it 'keeps at most tasks_kept finished jobs' do
      kept = JobRegistry.new(tasks_kept: 2, logger: Logger.new(File::NULL))
      main = kept.add_job(kind: :main)
      4.times { kept.add_job(kind: :command, requested_by: main) }
      # Snapshot so a drop during #finish cannot skip a job in the iteration.
      kept.jobs.dup.each(&:finish)

      # Measured: a finished foreground job OCCUPIES one of the tasks_kept slots
      # but is never itself dropped, so the main turn stays and the two newest
      # finished jobs fill the rest.
      expect(kept.jobs.map(&:id)).to eq([0, 4])
    end

    it 'never drops a running or pending job' do
      kept = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      main = kept.add_job(kind: :main)
      running = kept.add_job(kind: :command, requested_by: main)
      running.mark_running
      done = kept.add_job(kind: :command, requested_by: main)
      done.finish

      kept.add_job(kind: :command, requested_by: main).finish
      kept.add_job(kind: :command, requested_by: main).finish

      # The running job was never a drop candidate, so it survives the trim.
      expect(kept.jobs).to eq([main, running, kept.jobs.last])
    end

    it 'drops the OLDEST finished jobs first' do
      kept = JobRegistry.new(tasks_kept: 2, logger: Logger.new(File::NULL))
      main = kept.add_job(kind: :command)
      first = kept.add_job(kind: :command, requested_by: main)
      second = kept.add_job(kind: :command, requested_by: main)

      first.finish
      second.finish
      expect(kept.jobs.size).to eq(3)

      third = kept.add_job(kind: :command, requested_by: main)
      third.finish

      # Foreground is job #0 here, so the two newest finished jobs are kept.
      expect(kept.jobs.map(&:id)).to eq([0, 2, 3])
    end

    # The drop is not a plain "keep last N": a buffer's max_memory never cuts a
    # pending entry, and a dropped job cannot be read, so retention only removes
    # whole finished jobs.
    it 'a dropped job is gone from the list, not just emptied' do
      kept = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      fg = kept.add_job(kind: :command)
      old = kept.add_job(kind: :command, requested_by: fg)
      old.buffer.puts(:task, 'its record')
      old.finish
      newest = kept.add_job(kind: :command, requested_by: fg)
      newest.finish

      expect(kept.jobs).to eq([fg, newest])
      expect(kept.job(old.id)).to be_nil
    end

    # Cleanup for one-off jobs (the owner's pile-up report): a dropped explore
    # must not leave its worker thread alive beside a job nobody can read.
    it 'a dropped job retires: its worker thread ends with the drop' do
      kept = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      fg = kept.add_job(kind: :main)
      old = kept.add_job(kind: :sub_agent, requested_by: fg, turn_engine: spec_turn_engine)
      old.worker = kept.worker_for(old)
      alive_before = old.worker.alive?
      old.finish
      kept.add_job(kind: :command, requested_by: fg).finish

      expect(alive_before).to be true
      expect(kept.job(old.id)).to be_nil
      expect(old.worker).to be_nil
      expect(old.turn_engine).to be_nil
    end

    it 'a job removed through #remove_job retires too' do
      job = registry.add_job(kind: :sub_agent, turn_engine: spec_turn_engine)
      job.worker = registry.worker_for(job)
      job.finish

      registry.remove_job(job)

      expect(job.worker).to be_nil
      expect(job.turn_engine).to be_nil
    end

    # Keep-open lifecycle (doc/task_model_design.md): a finished job that still
    # owes a delivery is a live peer. Trimming it would strand the value it
    # posted and end a conversation mid-way.
    it 'never drops a finished job whose delivery is still unclaimed' do
      kept = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      main = kept.add_job(kind: :main)
      # The value sits in the REQUESTER's queue, so the requester is the job the
      # rule keeps while the answer is unread; a child that already answered has
      # nothing left to hold.
      # The requester is a live worker here (the foreground turn), so the
      # delivery is held for its claim point rather than read away at once.
      main.mark_running
      peer = kept.add_job(kind: :sub_agent, requested_by: main)
      peer.finish('findings')
      # The requester has not read it yet: peer owes main an answer.
      expect(kept.live_peer?(main)).to be true
      expect(kept.live_peer?(peer)).to be false

      kept.add_job(kind: :command, requested_by: main).finish

      expect(kept.job(main.id)).to equal(main)
      # Both finished jobs answered main, and main has read neither.
      expect(main.pending_peer_deliveries).to eq(2)
    end

    it 'drops a finished job once its delivery has been claimed' do
      kept = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      main = kept.add_job(kind: :main)
      main.mark_running
      peer = kept.add_job(kind: :sub_agent, requested_by: main)
      peer.finish('findings')
      main.take_held_notes

      expect(kept.live_peer?(peer)).to be false
      kept.add_job(kind: :command, requested_by: main).finish

      expect(kept.jobs).not_to include(peer)
    end

    it 'a job waiting for an answer is a live peer too' do
      main = registry.add_job(kind: :main)
      main.mark_awaiting

      expect(registry.live_peer?(main)).to be true
    end
  end

  # issue #458 / #286: the run record lives on the registry (the FOREGROUND job's
  # buffer), not on the single-turn engine. The user's own line is one side of it
  # (role :user), the model/command side the other, and both land through the
  # single main-thread writer. max_saved 0 disables the whole path.
  describe 'run record / resume replay (issue #458)' do
    def recorded(reg) = reg.foreground_buffer.replay_tail

    it 'records a user prompt as a :user/:user entry (the renderer labels it)' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      reg.add_job(kind: :main)
      reg.record_user_prompt('fix the parser')

      expect(recorded(reg).map { |e| [e.type, e.origin, e.content] }).to eq(
        [[:user, :user, 'fix the parser']]
      )
    end

    it 'caps the window at max_saved (oldest prompts drop)' do
      reg = JobRegistry.new(max_saved: 2, logger: Logger.new(File::NULL))
      reg.add_job(kind: :main)
      reg.record_user_prompt('one')
      reg.record_user_prompt('two')
      reg.record_user_prompt('three')

      expect(recorded(reg).map(&:content)).to eq(['two', 'three'])
    end

    it 'records the model/tool side through the single writer, spinner stays in the head' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      reg.add_job(kind: :main)
      reg.record_report_output(type: :response, origin: 'session_manager', content: 'the answer')
      reg.record_report_output(type: :spinner_detail, origin: :turn_engine,
                               content: { message: 'Working' })
      reg.record_report_output(type: :status_ok, origin: 'file.read', content: 'ok')

      expect(recorded(reg).map(&:type)).to eq(%i[response status_ok])
      expect(reg.foreground_buffer.head.map(&:type)).to eq([:spinner_detail])
    end

    it 'replay_tail_for_save is the Entry#to_h form of the window' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      reg.add_job(kind: :main)
      reg.record_user_prompt('do the thing')

      expect(reg.replay_tail_for_save).to eq(
        [{ type: :user, origin: :user, content: 'do the thing' }]
      )
    end

    # job: names whose own buffer carries the record. A foreground job is written
    # directly; a job outside it goes through the event path so its entry keeps
    # its own job id in the shared queue instead of landing in the foreground
    # record the user is looking at.
    it 'records into the named job own buffer' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      main = reg.add_job(kind: :main)
      sub  = reg.add_job(kind: :sub_agent, requested_by: main)
      reg.record_user_prompt('to the sub-agent', job: sub)

      expect(sub.buffer.tail.map(&:content)).to include('to the sub-agent')
      expect(main.buffer.tail.map(&:content)).to be_empty
      expect(reg.replay_tail_for_job(sub.id)).to eq(
        [{ type: :user, origin: :user, content: 'to the sub-agent' }]
      )
    end

    it 'caps a named job buffer at its own max_saved window' do
      reg = JobRegistry.new(max_saved: 1, logger: Logger.new(File::NULL))
      main = reg.add_job(kind: :main)
      sub  = reg.add_job(kind: :sub_agent, requested_by: main)
      reg.record_user_prompt('first', job: sub)
      reg.record_user_prompt('second', job: sub)

      expect(reg.replay_tail_for_job(sub.id).map { |e| e[:content] }).to eq(['second'])
    end

    it 'records nothing when max_saved is 0 (the disable)' do
      reg = JobRegistry.new(max_saved: 0, logger: Logger.new(File::NULL))
      reg.add_job(kind: :main)
      reg.record_user_prompt('ignored')
      reg.record_report_output(type: :response, origin: 'session_manager', content: 'ignored too')

      expect(recorded(reg)).to be_empty
      expect(reg.replay_tail_for_save).to eq([])
    end

    # A resumed run seeds its record from the saved tail so the startup banner can
    # redraw the last topic; restore() re-symbols the JSON's string type/origin.
    it 'seeds the run record from a saved replay_tail' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      reg.add_job(kind: :main)
      reg.restore_replay_tail([
        { type: 'user', origin: 'user', content: 'do the thing' },
        { type: 'response', origin: 'session_manager', content: 'done' }
      ])

      expect(recorded(reg).map { |e| [e.type, e.origin, e.content] }).to eq(
        [[:user, :user, 'do the thing'], [:response, :session_manager, 'done']]
      )
    end

    it 'does not seed the run record when max_saved is 0' do
      reg = JobRegistry.new(max_saved: 0, logger: Logger.new(File::NULL))
      reg.add_job(kind: :main)
      reg.restore_replay_tail([{ type: 'user', origin: 'user', content: 'should not appear' }])

      expect(recorded(reg)).to be_empty
    end

    # issue #548: a saved tail belongs to the job it was recorded for, so seeding
    # names that job and lands in ITS buffer - not in whatever job happens to be
    # foreground while the system is being rebuilt.
    it 'seeds a named job own buffer, not the foreground one' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      main = reg.add_job(kind: :main)
      sub  = reg.add_job(kind: :sub_agent, requested_by: main)
      reg.restore_replay_tail(
        [{ type: 'response', origin: 'session_manager', content: 'sub shown' }],
        job: sub.id
      )

      expect(sub.buffer.replay_tail.map(&:content)).to eq(['sub shown'])
      expect(main.buffer.replay_tail).to be_empty
    end

    # Seeding APPENDS, and a resumed job is reached twice (once by the resume
    # pass, once by /jobs switch), so a tail lands only in a buffer that has
    # nothing recorded yet - a second call must not double the record.
    it 'seeds a job only once (the resume pass then a switch to it)' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      job = reg.add_job(kind: :main)
      tail = [{ type: 'user', origin: 'user', content: 'do the thing' }]
      reg.restore_replay_tail(tail, job: job.id)
      reg.restore_replay_tail(tail, job: job.id)

      expect(job.buffer.replay_tail.map(&:content)).to eq(['do the thing'])
    end

    it 'seeds nothing for an id the registry does not retain' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      reg.add_job(kind: :main)
      reg.restore_replay_tail([{ type: 'user', origin: 'user', content: 'x' }], job: 99)

      expect(reg.foreground_buffer.replay_tail).to be_empty
    end

    # issue #474: a slash-command report is a structured :list entry (title/
    # columns/items), NOT a fused row string. The payload survives the save ->
    # resume round trip symbol-keyed so a resumed run redraws the structure.
    it 'records a command report as a :list entry holding the structure' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      reg.add_job(kind: :main)
      payload = {
        title: 'Hosts:', kind: :bullet, columns: [:value],
        items: [{ value: 'a.example' }, { value: 'b.example' }]
      }
      reg.record_report_output(type: :list, origin: 'grant', content: payload)

      entry = recorded(reg).first
      expect(entry.type).to eq(:list)
      expect(entry.origin).to eq(:grant)
      expect(entry.content).to be_a(Hash)
      expect(entry.content[:items]).to eq([{ value: 'a.example' }, { value: 'b.example' }])
    end
  end

  # issue #548 increment 5: the exit decision asks "does ANY retained job own
  # session state?" across the whole job list, not just the foreground one.
  # issue #548 increment 4b: the saved tail of ANY retained job's own buffer,
  # not only the foreground one (the registry owns every job.buffer).
  describe '#replay_tail_for_job (issue #548)' do
    it 'reads a NON-foreground job buffer tail' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      main = reg.add_job(kind: :main)
      child = reg.add_job(kind: :sub_agent, requested_by: main)
      child.buffer.put(type: :response, origin: :session_manager, content: 'child answer')
      child.buffer.keep_window
      reg.foreground = main.id # foreground stays job 0

      expect(reg.replay_tail_for_job(child.id).map { |e| e[:content] }).to eq(['child answer'])
    end

    it 'returns empty for a job the registry does not retain' do
      reg = JobRegistry.new(logger: Logger.new(File::NULL))
      reg.add_job(kind: :main)

      expect(reg.replay_tail_for_job(99)).to eq([])
    end

    it 'returns empty when the saved window is disabled' do
      reg = JobRegistry.new(max_saved: 0, logger: Logger.new(File::NULL))
      child = reg.add_job(kind: :sub_agent)
      child.buffer.put(type: :response, origin: :session_manager, content: 'x')

      expect(reg.replay_tail_for_job(child.id)).to eq([])
    end
  end

  describe '#any_job_has_session_state? (issue #548)' do
    def turn_engine_with_session(non_empty)
      h = Object.new
      sess = Object.new
      sess.define_singleton_method(:empty?) { !non_empty }
      h.define_singleton_method(:session) { sess }
      h
    end

    it 'is false when no job has a turn_engine (a bare registry)' do
      registry.add_job(kind: :main)

      expect(registry.any_job_has_session_state?).to be(false)
    end

    it 'is false when the only job turn_engine has an empty chain' do
      registry.add_job(kind: :main, turn_engine: turn_engine_with_session(false))

      expect(registry.any_job_has_session_state?).to be(false)
    end

    it 'is true when a NON-foreground job accumulated a conversation' do
      registry.add_job(kind: :main, turn_engine: turn_engine_with_session(false))
      registry.add_job(kind: :sub_agent, turn_engine: turn_engine_with_session(true))
      registry.foreground = 0 # foreground stays the empty main job

      expect(registry.any_job_has_session_state?).to be(true)
    end

    it 'ignores a job the run never drove (turn_engine nil)' do
      registry.add_job(kind: :main, turn_engine: turn_engine_with_session(true))
      registry.add_job(kind: :timed) # no turn_engine - nothing to save

      expect(registry.any_job_has_session_state?).to be(true)
    end
  end

  # issue #548 F: the registry can ask a job to persist its own chain; it never
  # reads a running chain itself.
  describe '#request_save (issue #548 F)' do
    # The request is a queue event, not a call: the registry posts, the job's
    # own worker acts on it (worker_spec covers the write itself).
    it 'posts the request on the job own queue' do
      job = registry.add_job(kind: :sub_agent, turn_engine: Object.new)

      expect(registry.request_save(job.id)).not_to be_nil
      admitted = job.event_queue.admit_next(timeout: 0)
      expect(admitted).to have_attributes(kind: :save, job_id: job.id)
    end

    it 'returns nil for an id that names no job' do
      expect(registry.request_save(99)).to be_nil
    end
  end

  describe '#to_s' do
    it 'lists the jobs and names the foreground one' do
      main = registry.add_job(kind: :main)
      registry.add_job(kind: :command, requested_by: main)

      expect(registry.to_s).to eq(
        'registry: job #0 main pending, job #1 command pending (foreground job #0)')
    end
  end
end
