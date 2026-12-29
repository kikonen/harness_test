# frozen_string_literal: true

require 'spec_helper'
require 'output_buffer'
require 'logger'
require 'job'
require 'job_registry'

RSpec.describe Job do
  # The job's buffer and queue always come from a registry, so a spec that
  # asserts on a job must add it to one - a job the registry does not retain
  # cannot be answered or recorded into.
  let(:registry) { JobRegistry.new(logger: Logger.new(File::NULL)) }

  def add(node_kind, **kwargs)
    registry.add_job(kind: node_kind, **kwargs)
  end

  # An engine answers its session manager: Job#attach_turn_engine wires the manager
  # to the job, so a stand-in has one to answer with.
  def stand_in_turn_engine
    manager = double('manager')
    allow(manager).to receive(:owner_job=)
    Object.new.tap do |h|
      h.define_singleton_method(:name) { 'harness' }
      h.define_singleton_method(:session_manager) { manager }
    end
  end

  describe 'the node shape' do
    it 'has an id, a kind, a status, its own buffer and its own event queue' do
      job = add(:main)

      expect(job.id).to eq(0)
      expect(job.kind).to eq(:main)
      expect(job.status).to eq(:pending)
      expect(job.buffer).to be_a(OutputBuffer)
      expect(job.event_queue).to be_a(EventQueue)
    end

    # The node has NO outbox: its events go to the registry's ONE queue. This is
    # what keeps cross-job order defined, so a per-job outbox must not come back
    # (issue #286, doc/task_model_design.md).
    it 'has no outbox of its own' do
      expect(add(:main)).not_to respond_to(:outbox)
      expect(add(:main)).not_to respond_to(:outbox_empty?)
    end

    it 'accepts the four kinds on one list' do
      expect(described_class::KINDS).to eq(%i[main sub_agent command timed])

      described_class::KINDS.each do |kind|
        expect(add(kind).kind).to eq(kind)
      end
    end

    it 'refuses a kind outside the list' do
      expect {
        Job.new(id: 1, kind: :ghost, registry:, buffer: OutputBuffer.new)
      }.to raise_error(ArgumentError, /unknown job kind/)
    end

    it 'starts pending and moves to running' do
      job = add(:command)

      expect(job.pending?).to be true
      job.mark_running
      expect(job.running?).to be true
      expect(job.pending?).to be false
    end

    # The launch decision (issue #286 Step B): how a job was launched fixes its
    # lifecycle capabilities. A :spawn launch stays open (does not close on its
    # round's :done); every other launch - and the nil default - closes on done.
    it 'is one-off (closes on done) by default and stays open for a :spawn launch' do
      expect(add(:sub_agent).closes_on_done?).to be true
      expect(add(:sub_agent, launch: :explore).closes_on_done?).to be true
      expect(add(:sub_agent, launch: :spawn).closes_on_done?).to be false
      expect(add(:sub_agent).launch).to be_nil
      expect(add(:sub_agent, launch: :spawn).launch).to eq(:spawn)
    end

    # The type names a row of config/tool_manifests.yml; the job only carries it.
    it 'carries the type it was launched with, nil by default' do
      expect(add(:sub_agent).type).to be_nil
      expect(add(:sub_agent, type: :sub_agent_writer).type).to eq(:sub_agent_writer)
      expect(add(:sub_agent, type: :sub_agent_writer).launch).to be_nil
    end
  end

  describe 'the awaiting flag (issue #198 FIFO rule)' do
    it 'is not awaiting until the executor posts a request it waits on' do
      expect(add(:command).awaiting?).to be false
    end

    it 'is marked awaiting while a request is unanswered' do
      job = add(:command)
      job.mark_awaiting
      expect(job.awaiting?).to be true
    end

    # The answer IS the delivery, so respond clears the flag with it: this is
    # the one primitive every requester's answer routes through (also what an
    # interrupted turn delivers to a request it still owes).
    it 'clears with the answer a respond delivers' do
      job = add(:command)
      job.mark_awaiting
      job.respond('allow')

      expect(job.awaiting?).to be false
      expect(job.take_value(0)).to eq('allow')
    end

    # A job whose worker is LIVE blocks in that worker's own reply queue (the
    # request protocol), so the answer belongs there. Delivering it to the inbox
    # instead left the worker blocked forever: the spinner froze on the dialog
    # and the round never resumed.
    it 'answers a live worker through the worker, not the queue' do
      job = add(:main)
      worker = double('worker', alive?: true)
      job.worker = worker
      job.mark_awaiting

      expect(worker).to receive(:respond).with('allow')
      job.respond('allow')

      expect(job.awaiting?).to be false
      expect(job.inbox_empty?).to be true
    end

    # A blocked worker dispatches NOTHING until its answer arrives, so a submit
    # in that window is not "queued behind the answer" on the worker's own
    # queue - it waits in the inbox. The flag that names that window is the
    # awaiting flag alone: a live worker is not part of it, and no second
    # "who owes an answer" flag is needed.
    it 'has no awaiting flag of its own beyond the outstanding request' do
      job = add(:main)
      expect(job.awaiting?).to be false

      job.mark_awaiting
      expect(job.awaiting?).to be true

      expect(job.mark_awaiting(false)).to be false
      expect(job.awaiting?).to be false
    end

    # The status line's action-needed marker keys on the DIALOG kind, not on the
    # bare flag: an await no human is part of must not raise it (#753).
    describe 'the awaited kind (#753)' do
      it 'is nil while nothing is awaited' do
        job = add(:main)
        expect(job.awaiting_kind).to be_nil
        expect(job.awaiting_dialog?).to be false
      end

      it 'names a dialog request and answers the dialog question' do
        job = add(:main)
        job.mark_awaiting(true, kind: :dialog)
        expect(job.awaiting_kind).to eq(:dialog)
        expect(job.awaiting_dialog?).to be true
      end
      it 'does not call an await of another kind a dialog' do
        job = add(:main)
        job.mark_awaiting(true, kind: :consent)
        expect(job.awaiting?).to be true
        expect(job.awaiting_dialog?).to be false
      end

      it 'clears the kind with the wait, so a stale one never lingers' do
        job = add(:main)
        job.mark_awaiting(true, kind: :dialog)
        job.mark_awaiting(false)
        expect(job.awaiting_kind).to be_nil
        expect(job.awaiting_dialog?).to be false
      end
    end

  end

  # The value the caller awaits: the block's value lands as the :done event's
  # result, and the registry's finish is what stores it.
  describe '#result' do
    it 'is nil until the job finishes' do
      expect(add(:main).result).to be_nil
    end

    it 'is the value the finish was given' do
      job = add(:main)
      job.finish('3 findings')
      expect(job.result).to eq('3 findings')
    end
  end

  # issue #548: a save records the status, a resume reads it back. The JSON round
  # trip gives a String, and the retention rule needs the Symbol the job uses.
  describe '#restore_status (issue #548)' do
    it 'maps a saved status back to the Symbol the job uses' do
      job = add(:main)

      expect(job.restore_status('finished')).to eq(:finished)
      expect(job.status).to eq(:finished)
      expect(job.finished?).to be true
    end

    it 'accepts a Symbol too' do
      job = add(:main)

      expect(job.restore_status(:finished)).to eq(:finished)
      expect(job.status).to eq(:finished)
    end

    # A resumed run has no live rounds: a saved :running is what a killed or
    # interrupted run left behind, and restoring it makes the job look busy
    # forever (the stuck "running" resume report).
    it 'restores a saved :running as :pending - a resume has no live round' do
      job = add(:main)

      expect(job.restore_status('running')).to eq(:pending)
      expect(job.status).to eq(:pending)
      expect(job.running?).to be false
    end

    # :interrupted is the save's honest record of work left mid-turn; a resume
    # restores it as re-runnable (:pending), not as a live turn.
    it 'restores a saved :interrupted as :pending' do
      job = add(:main)

      expect(job.restore_status('interrupted')).to eq(:pending)
      expect(job.status).to eq(:pending)
      expect(job.running?).to be false
    end

    it 'leaves the status alone for a value that is not a status' do
      job = add(:main)
      job.mark_running

      expect(job.restore_status('cancelled')).to be_nil
      expect(job.status).to eq(:running)
    end
  end

  # The claim's owner is the round that made it (#823): run_round claims
  # :running at start, and its ensure releases it here - before the round's
  # :done is published - so a reader that sees a round's end never sees a
  # claim the round no longer holds.
  describe '#release_running (issue #823)' do
    it 'releases a :running claim back to :pending' do
      job = add(:main)
      job.mark_running

      expect(job.release_running).to eq(:pending)
      expect(job.status).to eq(:pending)
    end

    it 'is a no-op on a job that is not running' do
      job = add(:main)

      expect(job.release_running).to eq(:pending)
      expect(job.status).to eq(:pending)
    end

    it 'never re-opens a finished job: reopen belongs to mark_running' do
      job = add(:main)
      job.finish('findings')

      expect(job.release_running).to eq(:finished)
      expect(job.finished?).to be true
    end
  end

  # issue #548: a job is created BEFORE its agent exists (a registry job, a job
  # being restored) and receives its TurnEngine afterwards. One engine per job -
  # two would be two LLM loops driven by one inbox.
  describe '#attach_turn_engine (issue #548)' do
    it 'starts with no turn_engine - a job is not its agent' do
      expect(add(:sub_agent).turn_engine).to be_nil
    end

    it 'attaches the turn_engine the system built for it' do
      job = add(:sub_agent)

      expect(job.attach_turn_engine(stand_in_turn_engine)).to be(job.turn_engine)
      expect(job.turn_engine.name).to eq('harness')
    end

    it 'refuses a second turn_engine for the same job' do
      job = add(:main)
      job.attach_turn_engine(stand_in_turn_engine)

      expect { job.attach_turn_engine(stand_in_turn_engine) }
        .to raise_error(TurnEngineError, /job 0 already has a turn_engine/)
      expect(job.turn_engine.name).to eq('harness')
    end
  end

  # issue #286: a resume rebuilds saved jobs in arbitrary id order, so a peer can
  # be built before the parent it names. link_requester sets the saved edge after
  # construction, so agent.list's parent filter still finds the peer.
  describe '#link_requester (issue #286 resume re-link)' do
    it 'sets the live requester and the id it is read by' do
      parent = add(:main)
      peer   = add(:sub_agent, launch: :spawn) # built with no requester

      expect(peer.requester_id).to be_nil
      expect(peer.link_requester(parent)).to be(peer)
      expect(peer.requested_by).to be(parent)
      expect(peer.requester_id).to eq(parent.id)
    end

    # A recorded id naming no retained job is a dropped edge: linking nil leaves
    # the job orphaned rather than pointing it at a stale reference.
    it 'a nil link leaves the job orphaned (a dropped edge)' do
      peer = add(:sub_agent)
      peer.link_requester(nil)

      expect(peer.requested_by).to be_nil
      expect(peer.requester_id).to be_nil
    end

    # A re-linked edge is a real edge: the peer's finish answers its parent.
    it 'a re-linked peer answers its requester on finish' do
      parent = add(:main)
      peer   = add(:sub_agent, launch: :spawn)
      peer.link_requester(parent)

      peer.finish('still here')
      expect(parent.take_value(0)).to eq('still here')
    end
  end

  # issue #548 F: a save request reaches the job's own queue, where its worker
  # acts on it. The job never saves a chain itself (it would be a cross-thread
  # read) and the main thread never flips worker-side state - it only posts.
  describe '#request_save (issue #548 F)' do
    it 'posts one :save event on the job queue (no flag, no direct call)' do
      job = add(:main)
      job.attach_turn_engine(stand_in_turn_engine)

      job.request_save

      expect(job.event_queue.inbox_empty?).to be false
      admitted = job.event_queue.admit_next(timeout: 0)
      expect(admitted).to have_attributes(kind: :save)
      expect(admitted.shape).to eq(:none)
    end

    it 'posts nothing for a job with no agent (there is no chain to save)' do
      job = add(:command)

      expect(job.request_save).to be_nil
      expect(job.event_queue.inbox_empty?).to be true
    end
  end

  describe '#push_event (fan-in)' do
    it 'pushes onto the registry inbox with the job id on the event' do
      job = add(:main)
      event = job.push_event(type: :text, origin: :task, content: 'from job 0')

      expect(event[:job]).to eq(job.id)
      expect(registry.poll(0)).to eq(event)
    end

    # The job writes nothing itself: the registry is the only writer of the
    # buffer, which is the single-thread I/O rule unchanged.
    it 'never writes its own buffer - the registry is the only writer' do
      job = add(:main)

      job.push_event(type: :text, origin: :task, content: 'hello')
      expect(job.buffer.tail).to be_empty

      registry.tick(0)
      expect(job.buffer.tail.map(&:content)).to eq(['hello'])
    end

    it 'carries extra keys through to the queue' do
      event = add(:main).push_event(
        type: :spinner_detail, origin: :turn_engine, content: { message: 'working' })

      expect(event[:content][:message]).to eq('working')
    end

    it 'normalizes the type to a symbol' do
      event = add(:main).push_event(type: 'text', origin: 'task', content: 'line')

      expect(event[:type]).to eq(:text)
    end
  end

  describe 'the buffer key stays (origin, type)' do
    # Measured in analysis/286/repro.rb: over ONE shared buffer two jobs writing
    # the same (origin, type) stream collapse into one cell and their text is
    # joined; per-job buffers keep them two cells. The job is supplied by WHICH
    # buffer the cell lives in, so the key never gains a third field.
    it 'cannot name itself twice, so the job is not a key field' do
      shared = OutputBuffer.new
      shared.put(
        type: :response, origin: :task, content: 'answer from job 1', mode: :append)
      shared.put(
        type: :response, origin: :task, content: 'answer from job 2', mode: :append)

      expect(shared.head.size).to eq(1)
      expect(shared.cell(:task, :response).content).to eq(
        'answer from job 1answer from job 2')
    end

    it 'per-job buffers keep two same-key writes as two cells' do
      first = add(:sub_agent)
      second = add(:sub_agent, requested_by: first)

      first.buffer.put(
        type: :response, origin: :task, content: 'answer from job 1', mode: :append)
      second.buffer.put(
        type: :response, origin: :task, content: 'answer from job 2', mode: :append)

      expect(first.buffer.head.size).to eq(1)
      expect(second.buffer.head.size).to eq(1)
      expect(first.buffer.cell(:task, :response).content).to eq('answer from job 1')
      expect(second.buffer.cell(:task, :response).content).to eq('answer from job 2')
    end
  end

  describe 'dependencies are preconditions' do
    it 'is ready with no dependencies' do
      expect(add(:main).ready?).to be true
    end

    it 'waits for a job that has not finished' do
      dep = add(:command)
      node = add(:sub_agent, dependencies: [dep])

      expect(node.ready?).to be false
      dep.finish('found 3 callers')
      expect(node.ready?).to be true
    end

    # A timed job's precondition is a clock predicate, not another job, so a
    # plain job-to-job DAG is not enough (issue #181).
    it 'accepts a callable predicate for a non-job precondition' do
      opened = false
      node = add(:timed, dependencies: [-> { opened }])

      expect(node.ready?).to be false
      opened = true
      expect(node.ready?).to be true
    end
  end

  describe '#finish delivers to the requester' do
    it 'delivers the result to the requester queue, not to a shared one' do
      requester = add(:main)
      child = add(:command, requested_by: requester)

      child.finish('handle pid 4321')

      expect(child.finished?).to be true
      expect(requester.take_value(0)).to eq('handle pid 4321')
    end

    it 'cannot deliver twice (a second finish answers the requester again)' do
      requester = add(:main)
      child = add(:sub_agent, requested_by: requester)

      child.finish('findings')
      child.finish('findings again')

      expect(requester.take_value(0)).to eq('findings')
      expect(requester.take_value(0)).to be_nil
    end

    # A requester the registry has already dropped must still be answerable:
    # the finish routes through the registry by ID rather than a captured Job.
    it 'a finish whose requester is gone delivers nothing and raises nothing' do
      requester = add(:main)
      child = add(:sub_agent, requested_by: requester)
      registry.remove_job(requester)

      expect(child.finish('findings')).to eq('findings')
    end

    it 'a job with no requester finishes without error' do
      expect(add(:main).finish('done')).to eq('done')
    end
  end

  # issue #674: the heartbeat never re-asks a finished job (#665), and auto-save
  # OFF leaves a finished one-off no other mid-run writer, so finish saves the
  # ended chain once itself. Routed like SystemSaver#save_run: a worker with a
  # round running is asked (it owns its chain); a parked or missing worker is
  # written on the calling thread. The write is therefore DONE when finish
  # returns - no save outlives the job's own ending.
  describe '#finish saves the finished chain once (issue #674)' do
    # attach_turn_engine wires the manager to its job, so the stub answers that too.
    def manager_double
      manager = double('manager', save_job_session: nil)
      allow(manager).to receive(:owner_job=)
      manager
    end

    def turn_engine_with(manager)
      turn_engine = Object.new
      turn_engine.define_singleton_method(:session_manager) { manager }
      turn_engine
    end

    it 'asks the worker while its own round is still live' do
      manager = manager_double
      job = add(:sub_agent)
      job.attach_turn_engine(turn_engine_with(manager))
      job.worker = double('worker', alive?: true, turn_live?: true)

      job.finish('findings')

      expect(job.event_queue.admit_next(timeout: 0)).to have_attributes(kind: :save)
      expect(manager).not_to have_received(:save_job_session)
    end

    it 'writes it itself when the worker is parked with no round running' do
      manager = manager_double
      job = add(:sub_agent)
      job.attach_turn_engine(turn_engine_with(manager))
      job.worker = double('worker', alive?: true, turn_live?: false)

      job.finish('findings')

      expect(manager).to have_received(:save_job_session)
      expect(job.event_queue.inbox_empty?).to be true
    end

    it 'writes it itself when the job has no worker at all' do
      manager = manager_double
      job = add(:sub_agent)
      job.attach_turn_engine(turn_engine_with(manager))

      job.finish('findings')

      expect(manager).to have_received(:save_job_session)
      expect(job.event_queue.inbox_empty?).to be true
    end

    it 'saves nothing for a job with no turn_engine (no chain of its own)' do
      job = add(:command)
      job.worker = double('worker', alive?: true, turn_live?: false)

      job.finish('findings')

      expect(job.event_queue.inbox_empty?).to be true
    end

    it 'still finishes when the write fails: the exit save covers the job' do
      manager = manager_double
      allow(manager).to receive(:save_job_session).and_raise(Errno::EACCES)
      job = add(:sub_agent)
      job.attach_turn_engine(turn_engine_with(manager))

      expect(job.finish('findings')).to eq('findings')
      expect(job.finished?).to be true
    end
  end

  describe 'the event queue (the ONE incoming queue)' do
    it 'receives a value from the registry side' do
      job = add(:main)
      expect(job.deliver(:cancel)).to eq(:cancel)

      expect(job.inbox_empty?).to be false
      expect(job.take_value(0)).to eq(:cancel)
    end

    # The interrupted answer is a VALUE, distinct from a cancel token: a
    # requester reads it as the reply its tool must return.
    it 'the interrupted answer is distinct from a cancel value' do
      job = add(:main)
      job.deliver(described_class::INTERRUPTED_ANSWER)

      answer = job.take_value(0)
      expect(answer).to eq(described_class::INTERRUPTED_ANSWER)
      expect(answer).not_to eq(:cancel)
    end

    # A submit with no live worker to run it (a job whose worker has ended)
    # must stay held in the queue: dropping it there left the user's line
    # silently lost. The queue holds every submit in arrival order - there is
    # no second container that could override an earlier one.
    it 'keeps every held submit in arrival order when no live worker can run it' do
      job = add(:main)
      job.submit('steer me')

      expect(job.take_held_notes).to eq([['steer me', :note]])

      job.submit('first')
      job.submit('latest')
      expect(job.take_held_notes).to eq([['first', :note], ['latest', :note]])
    end

    # A peer's answer is held for the SAME claim point a held submit uses: the
    # live turn's request boundary. It reaches the model as a message naming
    # the job that sent it, so out-of-order answers are still attributable.
    it 'a held delivery is claimed as a message naming its sender' do
      peer = add(:sub_agent)
      job = add(:main)
      job.deliver('findings', from: peer.id)

      expect(job.take_held_notes).to eq(
        [["#{described_class::PEER_MESSAGE_PREFIX} (job ##{peer.id}): findings", :peer]])
      # Claimed once: a claimed value is not injected twice.
      expect(job.take_held_notes).to eq([])
    end

    # A peer's answer reaches a turn that may have long forgotten what it asked
    # that peer (an idle relay has no requesting turn at all). The ask recorded
    # when the peer was started rides into the message, so the receiving model
    # sees the question the answer answers, not a bare findings line (issue #612).
    it 'a held delivery names the ask it answers when the receiver recorded one' do
      peer = add(:sub_agent)
      job = add(:main)
      job.note_asked(peer.id, 'where is the parser defined')
      job.deliver('lib/parser.rb:12', from: peer.id)

      text, kind = job.take_held_notes.first
      expect(kind).to eq(:peer)
      expect(text).to eq(
        "#{described_class::PEER_MESSAGE_PREFIX} " \
        "(job ##{peer.id}, answering: where is the parser defined): lib/parser.rb:12")
    end

    # Each peer's answer carries ITS OWN ask, not the last one recorded: a parent
    # that started several peers must not label them all with one question.
    it 'labels each peer answer with its own ask, kept apart by id' do
      job = add(:main)
      job.note_asked(7, 'first question')
      job.note_asked(8, 'second question')
      job.deliver('answer a', from: 7)
      job.deliver('answer b', from: 8)

      texts = job.take_held_notes.map(&:first)
      expect(texts).to eq(
        ["#{described_class::PEER_MESSAGE_PREFIX} (job #7, answering: first question): answer a",
         "#{described_class::PEER_MESSAGE_PREFIX} (job #8, answering: second question): answer b"])
    end

    # A close is not an answer (#710): the nil delivery agent.close posts is
    # dropped at the claim point when no ask stands - the old shape framed it
    # as an empty reply to the peer's LAST ask and spent a parent turn on it.
    it 'drops a nil close delivery when no ask is outstanding' do
      peer = add(:sub_agent)
      job = add(:main)
      job.deliver(nil, from: peer.id)

      expect(job.take_held_notes).to eq([])
      expect(job.pending_peer_deliveries).to eq(0)
    end

    it 'injects a nil close as a close when its ask is still outstanding' do
      peer = add(:sub_agent)
      job = add(:main)
      job.note_asked(peer.id, 'where is the parser')
      job.deliver(nil, from: peer.id)

      text, kind = job.take_held_notes.first
      expect(kind).to eq(:peer)
      expect(text).to eq("#{described_class::PEER_MESSAGE_PREFIX} " \
                         "(job ##{peer.id}, closed without answering: where is the parser)")
    end

    # The bug's own shape (#710): the ask was answered, then the peer was
    # closed. The close must not arrive as a second, empty answer to the ask
    # already given.
    it 'consumes the ask with the answer, so a later close is dropped' do
      peer = add(:sub_agent)
      job = add(:main)
      job.note_asked(peer.id, 'ping')
      job.deliver('pong', from: peer.id)
      job.deliver(nil, from: peer.id)

      texts = job.take_held_notes.map(&:first)
      expect(texts).to eq(
        ["#{described_class::PEER_MESSAGE_PREFIX} (job ##{peer.id}, answering: ping): pong"])
    end

    it 'the idle claim drops an unowed nil close the same way' do
      peer = add(:sub_agent)
      job = add(:main)
      job.deliver(nil, from: peer.id)

      expect(job.take_peer_messages).to eq([])
      expect(job.pending_peer_deliveries).to eq(0)
    end

    it 'a delivery claimed through the await path consumes its ask too' do
      peer = add(:sub_agent)
      job = add(:main)
      job.note_asked(peer.id, 'ping')
      job.deliver('pong', from: peer.id)
      job.deliver(nil, from: peer.id)

      claimed = job.await_deliveries([peer.id], all: false, timeout: 0)
      expect(claimed[:deliveries][peer.id].payload).to eq('pong')
      expect(job.take_held_notes).to eq([])
    end

    it 'claims a held submit and a held delivery in the order they arrived' do
      job = add(:main)
      job.deliver('first answer', from: 7)
      job.submit('steering note')
      job.deliver('second answer', from: 8)

      notes = job.take_held_notes
      expect(notes.map { |text, _kind| text }).to eq(
        ["#{described_class::PEER_MESSAGE_PREFIX} (job #7): first answer",
         'steering note',
         "#{described_class::PEER_MESSAGE_PREFIX} (job #8): second answer"])
      expect(notes.map(&:last)).to eq(%i[peer note peer])
    end

    # The IDLE claim takes deliveries only. A submit the user typed while the
    # job idled is a TURN of its own and keeps its place in arrival order;
    # sweeping it into a peer's turn would make it a phantom mid-turn note.
    describe '#take_peer_messages (the idle claim takes deliveries only)' do
      it 'claims held deliveries in arrival order and leaves a held submit queued' do
        job = add(:main)
        job.deliver('first answer', from: 7)
        job.submit('steering note')
        job.deliver('second answer', from: 8)

        messages = job.take_peer_messages

        expect(messages).to eq(
          [["#{described_class::PEER_MESSAGE_PREFIX} (job #7): first answer", :peer],
           ["#{described_class::PEER_MESSAGE_PREFIX} (job #8): second answer", :peer]])
        # The submit is untouched: the worker still runs it as its own turn.
        expect(job.event_queue.pending_kinds).to eq([:submit])
        expect(job.pending_peer_deliveries).to eq(0)
      end

      it 'returns nothing when no delivery is held' do
        job = add(:main)
        job.submit('a turn')

        expect(job.take_peer_messages).to eq([])
        expect(job.event_queue.pending_kinds).to eq([:submit])
      end
    end

    # The keep-open test a retention rule reads: an unclaimed delivery means
    # the conversation is not over.
    it 'names itself a live peer while a delivery is unclaimed' do
      job = add(:main)
      expect(job.pending_peer_deliveries).to eq(0)

      job.deliver('findings', from: 1)
      expect(job.pending_peer_deliveries).to eq(1)

      job.take_held_notes
      expect(job.pending_peer_deliveries).to eq(0)
    end

    # issue #286 Step B threading: the counter is written on the SENDER's thread
    # (deliver) and read/decremented on another. A plain += can lose an update
    # under real contention, so every access takes @deliveries_lock. Concurrent
    # delivers must each be counted exactly once.
    it 'counts every concurrent delivery with no lost update' do
      job = add(:main)
      barrier = Queue.new
      senders = 8.times.map do
        Thread.new do
          barrier.pop
          50.times { |i| job.deliver("answer #{i}", from: 1) }
        end
      end
      8.times { barrier << :go }
      senders.each(&:join)

      expect(job.pending_peer_deliveries).to eq(8 * 50)
    end

    it 'a delivery from a peer names the peer on the event' do
      job = add(:main)
      job.deliver('answer', from: 3, correlation: 'ask-1')

      expect(job.take_value(0)).to eq('answer')
    end

    it 'take_value returns nil when nothing is waiting' do
      expect(add(:main).take_value(0)).to be_nil
    end
  end

  # Cleanup for one-off jobs (the owner's pile-up report): a job the registry
  # drops must take its worker thread and engine with it.
  describe '#retire (a dropped job ends its worker)' do
    def worker_turn_engine
      Class.new do
        def logger = Logger.new(File::NULL)
        def session_manager = self
        def save_job_session = nil
      end.new
    end

    it 'stops the worker thread and releases the turn_engine' do
      job = add(:sub_agent, turn_engine: worker_turn_engine)
      job.worker = registry.worker_for(job)
      job.finish('findings')
      expect(job.worker.alive?).to be true

      job.retire

      expect(job.worker).to be_nil
      expect(job.turn_engine).to be_nil
    end

    it 'is safe on a job with no worker and no turn_engine' do
      job = add(:command)
      job.finish

      expect { job.retire }.not_to raise_error
      expect(job.retire).to equal(job)
    end
  end

  # The close half of the lifecycle (issue #618): agent.close ends the peer's
  # worker thread NOW (so a later send cannot re-open it) but keeps its engine,
  # so a closed peer the roster still retains reads its model/reasoning/context
  # in /jobs history. The engine is released only at trim, where the history
  # entry snapshots it first. Retiring at close instead left blank cells.
  describe '#stop_worker (close ends the thread, keeps the turn_engine)' do
    def worker_turn_engine
      Class.new do
        def logger = Logger.new(File::NULL)
        def session_manager = self
        def save_job_session = nil
      end.new
    end

    it 'ends the worker thread but keeps the turn_engine until trim' do
      job = add(:sub_agent, turn_engine: worker_turn_engine)
      job.worker = registry.worker_for(job)
      job.finish('findings')
      expect(job.worker.alive?).to be true

      job.stop_worker

      expect(job.worker).to be_nil
      expect(job.turn_engine).not_to be_nil
    end

    it 'is safe on a job with no worker (nothing to stop, turn_engine stays)' do
      job = add(:sub_agent, turn_engine: worker_turn_engine)
      job.finish

      expect { job.stop_worker }.not_to raise_error
      expect(job.stop_worker).to equal(job)
      expect(job.turn_engine).not_to be_nil
    end
  end

  # issue #751: the idle line's [retry?] hint, the /jobs status cell and the
  # command all asked DIFFERENT questions, so the roster could advertise a retry
  # /retry then refused. One predicate, read by all three.
  describe '#retryable?' do
    def job_with_chain(pending)
      session = Object.new
      session.define_singleton_method(:pending?) { pending }
      turn_engine = Object.new
      turn_engine.define_singleton_method(:session) { session }
      add(:main, turn_engine:)
    end

    it 'is a live job whose chain ends unanswered' do
      expect(job_with_chain(true).retryable?).to be(true)
    end

    it 'is not a healthy idle job (its chain ends answered)' do
      expect(job_with_chain(false).retryable?).to be(false)
    end

    it 'is not a mid-round job: its in-flight request owns the chain' do
      job = job_with_chain(true)
      job.mark_running

      expect(job.retryable?).to be(false)
    end

    it 'is not a finished job: it already delivered, or was closed' do
      job = job_with_chain(true)
      job.finish(nil)

      expect(job.retryable?).to be(false)
    end

    it 'is not a job with no turn_engine at all' do
      expect(add(:main).retryable?).to be(false)
    end
  end

  describe '#to_s' do
    it 'names the job, its kind and its status' do
      expect(add(:main).to_s).to eq('job #0 main pending')
    end
  end
end
