# frozen_string_literal: true

require 'event_queue'
require 'queued_event'

# EventQueue: the per-job two-zone queue (issue #286 step 2). These specs pin
# the queue rules; the worker wiring arrives at step 3.
RSpec.describe EventQueue do
  def prompt(text = 'go', job_id: 0)
    QueuedEvent.build(kind: :prompt, job_id:, payload: text)
  end

  def note(text, job_id: 0)
    QueuedEvent.build(kind: :note, job_id:, payload: text)
  end

  def stop(job_id: 0)
    QueuedEvent.build(kind: :stop, job_id:)
  end

  def block_event(kind = :compact, job_id: 0)
    QueuedEvent.build(kind:, job_id:, block: -> {})
  end

  describe 'inbox -> staged' do
    it 'post is non-blocking and admit_next pulls the event in arrival order' do
      queue = described_class.new
      first = queue.post(prompt('one'))
      queue.post(note('two'))

      expect(queue.admit_next).to equal(first)
      expect(queue.pending_kinds).to eq([:prompt])
      expect(queue.admit_next).to have_attributes(kind: :note)
      expect(queue.pending_kinds).to eq(%i[prompt note])
    end

    it 'admit_next returns nil on timeout and admits nothing' do
      queue = described_class.new

      expect(queue.admit_next(timeout: 0.01)).to be_nil
      expect(queue.staged_size).to eq(0)
    end

    it 'admit_arrived drains everything already posted in one step' do
      queue = described_class.new
      queue.post(prompt('a'))
      queue.post(stop)
      queue.post(note('b'))

      expect(queue.admit_arrived).to eq(3)
      expect(queue.pending_kinds).to eq(%i[prompt stop note])
      expect(queue.admit_arrived).to eq(0)
    end

    it 'post is legal from another thread (the cross-thread channel)' do
      queue = described_class.new
      event = nil
      Thread.new { sleep 0.01; event = queue.post(prompt('late')) }

      expect(queue.admit_next(timeout: 2)).to equal(event)
    end
  end

  describe 'peek and dispatch (the processing window)' do
    it 'peek_processable returns the first staged event the window accepts' do
      queue = described_class.new
      queue.post(note('steer'))
      queue.post(prompt('run'))
      queue.admit_arrived

      head = queue.peek_processable(accepted_kinds: [:note])

      expect(head).to have_attributes(kind: :note)
      # peeking does not remove: the note stays until dispatched.
      expect(queue.staged_size).to eq(2)
      expect(queue.dispatch(head)).to equal(head)
      expect(queue.pending_kinds).to eq([:prompt])
    end

    it 'an event outside the window stays staged in arrival order' do
      queue = described_class.new
      queue.post(prompt('run'))
      queue.post(note('steer'))
      queue.admit_arrived

      expect(queue.peek_processable(accepted_kinds: [:note]))
        .to have_attributes(kind: :note)
      expect(queue.peek_processable(accepted_kinds: [])).to be_nil
      expect(queue.pending_kinds).to eq(%i[prompt note])
    end

    it 'control kinds are always processable, whatever the window' do
      queue = described_class.new
      queue.post(stop)
      queue.admit_arrived

      expect(queue.peek_processable(accepted_kinds: []))
        .to have_attributes(kind: :stop)
    end
  end

  describe 'discard_up_to (the :stop rule)' do
    it 'discards staged work up to and including the stop; later events survive' do
      queue = described_class.new
      queue.post(prompt('doomed'))
      queue.post(block_event)
      queue.post(stop)
      queue.post(note('after'))
      queue.admit_arrived

      discarded = queue.discard_up_to(:stop)

      expect(discarded.map(&:kind)).to eq(%i[prompt compact stop])
      expect(queue.pending_kinds).to eq([:note])
    end

    it 'discards nothing when no such kind is staged' do
      queue = described_class.new
      queue.post(prompt('fine'))
      queue.admit_arrived

      expect(queue.discard_up_to(:stop)).to eq([])
      expect(queue.pending_kinds).to eq([:prompt])
    end
  end

  # A live round's request boundary (Job#take_held_notes) claims the held
  # :note events out of the queue with take_staged so they cannot wait for the
  # round to end and reach some unrelated later turn.
  describe 'take_staged (a claim point takes one kind out of the queue)' do
    it 'takes every held note in arrival order and leaves the rest queued' do
      queue = described_class.new
      queue.post(prompt('run'))
      queue.post(note('first'))
      queue.post(note('second'))
      queue.admit_arrived

      taken = queue.take_staged(:note)

      expect(taken.map(&:payload)).to eq(['first', 'second'])
      expect(queue.pending_kinds).to eq([:prompt])
    end

    it 'takes nothing when no note is held' do
      queue = described_class.new
      queue.post(prompt('run'))
      queue.admit_arrived

      expect(queue.take_staged(:note)).to be_empty
      expect(queue.pending_kinds).to eq([:prompt])
    end

    # take_staged is a staged-window step only: what is still in the inbox is
    # not touched, so a claim point drains first (Worker#service_held_notes).
    it 'takes only what is staged and leaves the inbox untouched' do
      queue = described_class.new
      queue.post('a value')
      queue.post(note('steer'))
      queue.post('another value')

      expect(queue.take_staged(:note)).to be_empty
      expect(queue.inbox_empty?).to be false
      expect(queue.staged_empty?).to be true
      # Admitting pulls them in arrival order: a raw value reads as :deliver,
      # so the note is taken once everything has been staged.
      expect(queue.admit_arrived).to eq(3)
      expect(queue.take_staged(:note).map(&:payload)).to eq(['steer'])
      expect(queue.pending_kinds).to eq(%i[deliver deliver])
    end
  end

  # Owner rule: the queue has NO note rule of its own. A :prompt and a :note
  # are the same submit and the queue keeps arrival order for both; what each
  # one becomes is the worker's decision read from its own state (idle or
  # running), and latest-wins for two notes is the mailbox's rule
  # (TurnMailbox#user_note_text=), not the queue's.
  describe 'no kind is special to the queue (arrival order for every kind)' do
    it 'holds two notes in arrival order instead of overriding one' do
      queue = described_class.new
      queue.post(note('first'))
      queue.post(note('second'))
      queue.admit_arrived

      expect(queue.pending_kinds).to eq(%i[note note])
      expect(queue.take_staged(:note).map(&:payload)).to eq(['first', 'second'])
    end

    it 'a note queued behind a value does not displace it' do
      queue = described_class.new
      queue.post('a value')
      queue.post(note('steer'))
      queue.admit_arrived

      expect(queue.pending_kinds).to eq(%i[deliver note])
      expect(queue.take_staged(:note).map(&:payload)).to eq(['steer'])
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
      queue.post(prompt)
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
      expect { queue.take_staged(:note) }
        .to raise_error(RuntimeError, /staged window belongs to/)
    end

    it 'the owner thread keeps its claim for every staged step' do
      queue = described_class.new
      result = nil
      # The admission step claims the window for its thread; every later
      # staged step must run on THAT thread.
      owner = Thread.new do
        queue.post(prompt)
        admitted = queue.admit_next(timeout: 0.5)
        queue.post(note('x'))
        queue.admit_arrived
        peeked = queue.peek_processable(accepted_kinds: [:note])
        taken = queue.take_staged(:note)
        queue.discard_up_to(:stop)
        result = [admitted, peeked, taken]
      end
      owner.join

      expect(result[0]).to have_attributes(kind: :prompt)
      expect(result[1]).to have_attributes(kind: :note)
      expect(result[2].map(&:kind)).to eq([:note])
    end

    # post and the snapshot accessors are probes, not staged steps: legal from
    # any thread once the worker owns the window.
    it 'post and the snapshot probes stay legal from another thread' do
      queue = described_class.new
      admit_from_worker(queue)

      other = Thread.new do
        queue.post(note('from elsewhere'))
        [queue.pending_kinds, queue.staged_size, queue.inbox_empty?, queue.staged_empty?]
      end
      expect(other.join.value).to eq([[:prompt], 1, false, false])
    end
  end

  describe 'pending_kinds (the posting snapshot the main thread reads)' do
    it 'is a fresh array in arrival order, duplicates kept, inbox excluded' do
      queue = described_class.new
      queue.post(note('a'))
      queue.admit_arrived
      queue.post(note('b')) # still in the inbox, not staged

      kinds = queue.pending_kinds
      kinds << :prompt

      expect(queue.pending_kinds).to eq([:note])
      expect(queue.inbox_empty?).to be false
    end
  end
end
