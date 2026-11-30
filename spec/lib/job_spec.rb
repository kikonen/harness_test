# frozen_string_literal: true

require 'spec_helper'
require 'output_buffer'
require 'job'
require 'job_registry'

RSpec.describe Job do
  # The job's buffer and queue always come from a registry, so a spec that
  # asserts on a job must add it to one - a job the registry does not retain
  # cannot be answered or recorded into.
  let(:registry) { JobRegistry.new }

  def add(node_kind, **kwargs)
    registry.add_job(kind: node_kind, **kwargs)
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
    # queue - it waits in the inbox. Without this distinction a steering note
    # typed while a dialog was open was routed nowhere and lost.
    it 'is request_pending only while a live worker owes an answer' do
      job = add(:main)
      expect(job.request_pending?).to be false

      job.mark_awaiting
      expect(job.request_pending?).to be false # awaiting, but nobody drives it

      job.worker = double('worker', alive?: true)
      expect(job.request_pending?).to be true

      job.worker = double('worker', alive?: false)
      expect(job.request_pending?).to be false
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

      expect(job.restore_status(:running)).to eq(:running)
      expect(job.status).to eq(:running)
    end

    it 'leaves the status alone for a value that is not a status' do
      job = add(:main)
      job.mark_running

      expect(job.restore_status('cancelled')).to be_nil
      expect(job.status).to eq(:running)
    end
  end

  # issue #548: a job is created BEFORE its agent exists (a registry job, a job
  # being restored) and receives its Harness afterwards. One harness per job -
  # two would be two LLM loops driven by one inbox.
  describe '#attach_harness (issue #548)' do
    def stand_in_harness
      Object.new.tap { |h| h.define_singleton_method(:name) { 'harness' } }
    end

    it 'starts with no harness - a job is not its agent' do
      expect(add(:sub_agent).harness).to be_nil
    end

    it 'attaches the harness the system built for it' do
      job = add(:sub_agent)

      expect(job.attach_harness(stand_in_harness)).to be(job.harness)
      expect(job.harness.name).to eq('harness')
    end

    it 'refuses a second harness for the same job' do
      job = add(:main)
      job.attach_harness(stand_in_harness)

      expect { job.attach_harness(stand_in_harness) }
        .to raise_error(HarnessError, /job 0 already has a harness/)
      expect(job.harness.name).to eq('harness')
    end
  end

  # issue #548 F: a save request reaches the job's agent, which saves on its own
  # thread. The job never saves a chain itself (it would be a cross-thread read).
  describe '#request_save (issue #548 F)' do
    def saving_harness
      Object.new.tap do |h|
        h.instance_variable_set(:@hits, 0)
        h.define_singleton_method(:request_save) { @hits += 1 }
        h.define_singleton_method(:hits) { @hits }
      end
    end

    it 'asks the attached agent to save (one request, one flag flip)' do
      job = add(:main)
      harness = saving_harness
      job.attach_harness(harness)

      job.request_save
      expect(harness.hits).to eq(1)
    end

    it 'is a no-op for a job with no agent (nothing to save)' do
      expect { add(:command).request_save }.not_to raise_error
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
        type: :spinner_detail, origin: :harness, content: { message: 'working' })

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

    it 'a job with no requester finishes without error' do
      expect(add(:main).finish('done')).to eq('done')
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

    # A note with no live worker to dispatch it (a job whose worker has ended)
    # must stay held in the queue: dropping it there left the user's line
    # silently lost. The queue holds every note in arrival order - latest-wins
    # is the mailbox's rule (TurnMailbox#user_note_text=), applied where the
    # worker claims the notes, not the queue's.
    it 'keeps every note held in arrival order when no live worker can dispatch it' do
      job = add(:main)
      note = { type: :note, content: 'steer me' }
      job.deliver(note)

      expect(job.take_held_notes).to eq([{ type: :note, content: 'steer me' }])

      job.deliver({ type: :note, content: 'first' })
      job.deliver({ type: :note, content: 'latest' })
      expect(job.take_held_notes).to eq([{ type: :note, content: 'first' },
                                         { type: :note, content: 'latest' }])
    end

    it 'take_value returns nil when nothing is waiting' do
      expect(add(:main).take_value(0)).to be_nil
    end
  end

  describe '#to_s' do
    it 'names the job, its kind and its status' do
      expect(add(:main).to_s).to eq('job #0 main pending')
    end
  end
end
