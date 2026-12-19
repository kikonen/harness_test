# frozen_string_literal: true

require 'event_queue'
require 'queued_event'

# EventQueue: the per-job two-zone queue (issue #286 step 2). These specs pin
# the queue rules; the worker wiring arrives at step 3.
RSpec.describe EventQueue do
  # ONE kind for the user's text (owner rule, issue #286): a submit. The queue
  # never learns whether it became a turn or a held note - that is the worker's
  # decision read from its own state.
  def submit(text = 'go', job_id: 0)
    QueuedEvent.build(kind: :submit, job_id:, payload: text)
  end

  def deliver(value, job_id: 0)
    QueuedEvent.build(kind: :deliver, job_id:, payload: value)
  end

  def stop(job_id: 0)
    QueuedEvent.build(kind: :stop, job_id:)
  end

  def block_event(kind = :compact, job_id: 0)
    QueuedEvent.build(kind:, job_id:, block: -> {})
  end

  def compact(block = -> {})
    QueuedEvent.build(kind: :compact, job_id: 0, block:)
  end

  describe 'inbox -> staged' do
    it 'post is non-blocking and admit_next pulls the event in arrival order' do
      queue = described_class.new
      first = queue.post(submit('one'))
      queue.post(deliver('two'))

      expect(queue.admit_next).to equal(first)
      expect(queue.pending_kinds).to eq([:submit])
      expect(queue.admit_next).to have_attributes(kind: :deliver)
      expect(queue.pending_kinds).to eq(%i[submit deliver])
    end

    it 'admit_next returns nil on timeout and admits nothing' do
      queue = described_class.new

      expect(queue.admit_next(timeout: 0.01)).to be_nil
      expect(queue.staged_size).to eq(0)
    end

    it 'admit_arrived drains everything already posted in one step' do
      queue = described_class.new
      queue.post(submit('a'))
      queue.post(stop)
      queue.post(deliver('b'))

      expect(queue.admit_arrived).to eq(3)
      expect(queue.pending_kinds).to eq(%i[submit stop deliver])
      expect(queue.admit_arrived).to eq(0)
    end

    it 'post is legal from another thread (the cross-thread channel)' do
      queue = described_class.new
      event = nil
      Thread.new { sleep 0.01; event = queue.post(submit('late')) }

      expect(queue.admit_next(timeout: 2)).to equal(event)
    end
  end

  describe 'peek and dispatch (the processing window)' do
    it 'peek_processable returns the first staged event the window accepts' do
      queue = described_class.new
      queue.post(deliver('steer'))
      queue.post(submit('run'))
      queue.admit_arrived

      head = queue.peek_processable(accepted_kinds: [:deliver])

      expect(head).to have_attributes(kind: :deliver)
      # peeking does not remove: the value stays until dispatched.
      expect(queue.staged_size).to eq(2)
      expect(queue.dispatch(head)).to equal(head)
      expect(queue.pending_kinds).to eq([:submit])
    end

    it 'an event outside the window stays staged in arrival order' do
      queue = described_class.new
      queue.post(submit('run'))
      queue.post(deliver('steer'))
      queue.admit_arrived

      expect(queue.peek_processable(accepted_kinds: [:deliver]))
        .to have_attributes(kind: :deliver)
      expect(queue.peek_processable(accepted_kinds: [])).to be_nil
      expect(queue.pending_kinds).to eq(%i[submit deliver])
    end

    it 'control kinds are always processable, whatever the window' do
      queue = described_class.new
      queue.post(stop)
      queue.admit_arrived

      expect(queue.peek_processable(accepted_kinds: []))
        .to have_attributes(kind: :stop)
    end

    # The +control+ flag is the CLAIMER's policy, not a rule of the window: a
    # claim point that cannot RUN a signal (a live round's safe point has no
    # block to call on a shape-:none event) passes control: false so the signal
    # stays staged for the claim point that owns its discard rule.
    it 'control: false claims by kind only and leaves the signal staged' do
      queue = described_class.new
      queue.post(submit('run'))
      queue.post(stop)
      queue.post(compact)
      queue.admit_arrived

      expect(queue.peek_processable(accepted_kinds: [:compact], control: false))
        .to have_attributes(kind: :compact)
      expect(queue.peek_processable(accepted_kinds: [:compact]))
        .to have_attributes(kind: :stop)
      expect(queue.pending_kinds).to eq(%i[submit stop compact])
    end

    describe 'peek_staged_signal' do
      it 'names the signal whatever the window holds before it' do
        queue = described_class.new
        queue.post(submit('doomed'))
        queue.post(stop)
        queue.admit_arrived

        # A signal outranks arrival order because the work staged BEFORE it is
        # dead; the peek leaves it in the window for #discard_up_to(:stop).
        expect(queue.peek_staged_signal).to have_attributes(kind: :stop)
        expect(queue.staged_size).to eq(2)
      end

      it 'is nil when the window holds no signal' do
        queue = described_class.new
        queue.post(submit)
        queue.post(deliver('x'))
        queue.admit_arrived

        expect(queue.peek_staged_signal).to be_nil
      end

      # The idle claim reaches a staged :save the same way: like a stop it
      # carries nothing, so the shape table puts it in the signal class.
      it 'names a save ask too (shape :none carries neither payload nor block)' do
        queue = described_class.new
        queue.post(submit('run'))
        queue.post(QueuedEvent.build(kind: :save, job_id: 0))
        queue.admit_arrived

        expect(queue.peek_staged_signal).to have_attributes(kind: :save)
      end
    end
  end

  describe 'discard_up_to (the :stop rule)' do
    it 'discards staged work up to and including the stop; later events survive' do
      queue = described_class.new
      queue.post(submit('doomed'))
      queue.post(block_event)
      queue.post(stop)
      queue.post(deliver('after'))
      queue.admit_arrived

      discarded = queue.discard_up_to(:stop)

      expect(discarded.map(&:kind)).to eq(%i[submit compact stop])
      expect(queue.pending_kinds).to eq([:deliver])
    end

    it 'discards nothing when no such kind is staged' do
      queue = described_class.new
      queue.post(submit('fine'))
      queue.admit_arrived

      expect(queue.discard_up_to(:stop)).to eq([])
      expect(queue.pending_kinds).to eq([:submit])
    end
  end

  # A live round's request boundary (Job#take_held_notes) claims the held
  # :submit events out of the queue with take_staged so they cannot wait for the
  # round to end and reach some unrelated later turn.
  describe 'take_staged (a claim point takes one kind out of the queue)' do
    it 'takes every held submit in arrival order and leaves the rest queued' do
      queue = described_class.new
      queue.post(deliver('run'))
      queue.post(submit('first'))
      queue.post(submit('second'))
      queue.admit_arrived

      taken = queue.take_staged(:submit)

      expect(taken.map(&:payload)).to eq(['first', 'second'])
      expect(queue.pending_kinds).to eq([:deliver])
    end

    it 'takes nothing when no submit is held' do
      queue = described_class.new
      queue.post(deliver('run'))
      queue.admit_arrived

      expect(queue.take_staged(:submit)).to be_empty
      expect(queue.pending_kinds).to eq([:deliver])
    end

    # take_staged is a staged-window step only: what is still in the inbox is
    # not touched, so a claim point drains first (Job#take_held_notes).
    it 'takes only what is staged and leaves the inbox untouched' do
      queue = described_class.new
      queue.post('a value')
      queue.post(submit('steer'))
      queue.post('another value')

      expect(queue.take_staged(:submit)).to be_empty
      expect(queue.inbox_empty?).to be false
      expect(queue.staged_empty?).to be true
      # Admitting pulls them in arrival order: a raw value reads as :deliver,
      # so the submit is taken once everything has been staged.
      expect(queue.admit_arrived).to eq(3)
      expect(queue.take_staged(:submit).map(&:payload)).to eq(['steer'])
      expect(queue.pending_kinds).to eq(%i[deliver deliver])
    end
  end

  # A claim that owns TWO kinds at once (a turn's held submits and a peer's held
  # answers) selects them from #snapshot and drops them by identity, so the
  # interleaving the queue was built to keep survives the claim.
  describe '#drop_staged (a claim keeps the interleaving)' do
    it 'drops exactly the named events and leaves the rest staged in order' do
      queue = described_class.new
      queue.post(deliver('answer 1'))
      queue.post(submit('steer'))
      queue.post(deliver('answer 2'))
      queue.post(compact)
      queue.admit_arrived
      held = queue.snapshot.reject { |event| event.kind == :compact }

      queue.drop_staged(held)

      expect(queue.pending_kinds).to eq([:compact])
    end

    it 'snapshot hands back the staged events themselves, arrival order' do
      queue = described_class.new
      queue.post(submit('one'))
      queue.post(deliver('two'))
      queue.admit_arrived

      expect(queue.snapshot.map(&:payload)).to eq(['one', 'two'])
    end
  end

  # Owner rule: the queue has NO note rule of its own. There is only one submit
  # kind and the queue keeps arrival order for every kind; what a submit
  # becomes is the worker's decision read from its own state (idle or running),
  # and there is no second container that could override an earlier submit.
  describe 'no kind is special to the queue (arrival order for every kind)' do
    it 'holds two submits in arrival order instead of overriding one' do
      queue = described_class.new
      queue.post(submit('first'))
      queue.post(submit('second'))
      queue.admit_arrived

      expect(queue.pending_kinds).to eq(%i[submit submit])
      expect(queue.take_staged(:submit).map(&:payload)).to eq(['first', 'second'])
    end

    it 'a submit queued behind a value does not displace it' do
      queue = described_class.new
      queue.post('a value')
      queue.post(submit('steer'))
      queue.admit_arrived

      expect(queue.pending_kinds).to eq(%i[deliver submit])
      expect(queue.take_staged(:submit).map(&:payload)).to eq(['steer'])
      # The value was already staged by the admit above: the queue reads it in
      # arrival order, and nothing displaces it.
      expect(queue.pending_kinds).to eq([:deliver])
    end
  end

  # Owner rule: the main thread may only post. Everything that inspects or
  # reorders the staged window belongs to the ONE thread that first admitted
  # an event (the worker); a foreign staged step is the race the unified queue
  # exists to prevent, and the queue raises on it.
  describe 'staged-window ownership (the queue enforces the thread rule)' do
    def admit_from_worker(queue)
      queue.post(submit)
      worker = Thread.new { queue.admit_next(timeout: 0.5) }
      worker.join
    end

    it 'admission names the staged window owner and a foreign staged step raises' do
      queue = described_class.new
      admit_from_worker(queue)

      expect { queue.peek_processable(accepted_kinds: []) }
        .to raise_error(RuntimeError, /staged window belongs to/)
      expect { queue.dispatch(queue.pending_kinds.first) }
        .to raise_error(RuntimeError, /staged window belongs to/)
      expect { queue.discard_up_to(:stop) }
        .to raise_error(RuntimeError, /staged window belongs to/)
      expect { queue.take_staged(:submit) }
        .to raise_error(RuntimeError, /staged window belongs to/)
    end

    # A thread that is gone can never stage again, so a force-stop hands the
    # window back (Worker#stop releases the claim once the thread is dead): the
    # rule is about TWO LIVE threads, and the next thread to admit names the
    # window. That is the read a finished peer's answer needs (Job#take_value),
    # and what a worker rebuilt on the same job starts from.
    it 'a released window is open to the next thread that claims it' do
      queue = described_class.new
      admit_from_worker(queue)

      queue.release_worker_claim

      expect(queue.take_staged(:submit).map(&:kind)).to eq([:submit])
      expect(queue.staged_empty?).to be(true)
    end

    it 'the owner thread keeps its claim for every staged step' do
      queue = described_class.new
      result = nil
      # The admission step claims the window for its thread; every later
      # staged step must run on THAT thread.
      owner = Thread.new do
        queue.post(submit)
        admitted = queue.admit_next(timeout: 0.5)
        queue.post(submit('x'))
        queue.admit_arrived
        peeked = queue.peek_processable(accepted_kinds: [:submit])
        taken = queue.take_staged(:submit)
        queue.discard_up_to(:stop)
        result = [admitted, peeked, taken]
      end
      owner.join

      expect(result[0]).to have_attributes(kind: :submit)
      expect(result[1]).to have_attributes(kind: :submit)
      expect(result[2].map(&:kind)).to eq([:submit, :submit])
    end

    # post and the snapshot accessors are probes, not staged steps: legal from
    # any thread once the worker owns the window.
    it 'post and the snapshot probes stay legal from another thread' do
      queue = described_class.new
      admit_from_worker(queue)

      other = Thread.new do
        queue.post(submit('from elsewhere'))
        [queue.pending_kinds, queue.staged_size, queue.inbox_empty?, queue.staged_empty?]
      end
      expect(other.join.value).to eq([[:submit], 1, false, false])
    end
  end

  describe 'pending_kinds (the posting snapshot the main thread reads)' do
    it 'is a fresh array in arrival order, duplicates kept, inbox excluded' do
      queue = described_class.new
      queue.post(submit('a'))
      queue.admit_arrived
      queue.post(submit('b')) # still in the inbox, not staged

      kinds = queue.pending_kinds
      kinds << :submit

      expect(queue.pending_kinds).to eq([:submit])
      expect(queue.inbox_empty?).to be false
    end
  end
end
