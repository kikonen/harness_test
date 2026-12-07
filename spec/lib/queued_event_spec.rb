# frozen_string_literal: true

require 'queued_event'

# QueuedEvent: the PORO a job's EventQueue carries (issue #286 step 1). These
# specs pin the shape contract only - the queue rules live in EventQueue's own
# spec.
RSpec.describe QueuedEvent do
  describe 'shape contract' do
    it 'a submit carries its text and its shape is text' do
      ev = described_class.build(kind: :submit, job_id: 3, payload: 'hello')

      expect(ev.kind).to eq(:submit)
      expect(ev.job_id).to eq(3)
      expect(ev.payload).to eq('hello')
      expect(ev.block).to be_nil
      expect(ev.shape).to eq(:text)
    end

    # The same verb the user typed arrives as a text submit whatever the
    # worker's state: whether it becomes a turn or a held note is the worker's
    # decision, not a second kind (owner rule, issue #286).
    it 'a delivered value carries its payload and its shape is value' do
      ev = described_class.build(kind: :deliver, job_id: 3, payload: 'steer')

      expect(ev.shape).to eq(:value)
      expect(ev.payload).to eq('steer')
    end

    it 'a control kind carries neither payload nor block' do
      ev = described_class.build(kind: :stop, job_id: 0)

      expect(ev.shape).to eq(:none)
      expect(ev.payload).to be_nil
      expect(ev.block).to be_nil
    end

    it 'a block kind carries the sender-owned Proc' do
      blk = -> { :work }
      ev = described_class.build(kind: :compact, job_id: 1, block: blk)

      expect(ev.shape).to eq(:block)
      expect(ev.block).to equal(blk)
      expect(ev.payload).to be_nil
    end
    # A value that answers somebody else's ask names WHO sent it and WHICH ask
    # it answers; the queue carries both and interprets neither.
    it 'a delivered value can name its sender and the ask it answers' do
      ev = described_class.build(kind: :deliver, job_id: 0, payload: 'findings',
                                 from: 4, correlation: 'ask-2')

      expect(ev.from).to eq(4)
      expect(ev.correlation).to eq('ask-2')
    end

    it 'a plain event names no sender and answers no ask' do
      ev = described_class.build(kind: :submit, job_id: 0, payload: 'text')

      expect(ev.from).to be_nil
      expect(ev.correlation).to be_nil
    end

  end

  describe 'rejected shapes (programming errors, not runtime surprises)' do
    it 'rejects an unknown kind' do
      expect { described_class.build(kind: :frobnicate, job_id: 0) }
        .to raise_error(ArgumentError, /unknown queued event kind/)
    end

    # A submit is the user's text: an empty one is not an input at all.
    it 'rejects a submit with no text' do
      expect { described_class.build(kind: :submit, job_id: 0) }
        .to raise_error(ArgumentError, /:submit event needs payload text/)
      expect { described_class.build(kind: :submit, job_id: 0, payload: '  ') }
        .to raise_error(ArgumentError, /:submit event needs payload text/)
    end

    it 'rejects a delivered value with no payload supplied' do
      expect { described_class.build(kind: :deliver, job_id: 0) }
        .to raise_error(ArgumentError, /:deliver event needs a payload value/)
    end

    # A job that finishes with no result still answers its requester: a nil
    # payload is a value, so it must be accepted.
    it 'accepts a delivered value that IS nil' do
      ev = described_class.build(kind: :deliver, job_id: 0, payload: nil)

      expect(ev.shape).to eq(:value)
      expect(ev.payload).to be_nil
    end

    it 'rejects a block kind with no Proc' do
      expect { described_class.build(kind: :retry, job_id: 0) }
        .to raise_error(ArgumentError, /:retry event needs a block/)
      expect { described_class.build(kind: :retry, job_id: 0, block: 'text') }
        .to raise_error(ArgumentError, /:retry event needs a block/)
    end

    it 'rejects a control kind smuggled with a block' do
      expect { described_class.build(kind: :stop, job_id: 0, block: -> {}) }
        .to raise_error(ArgumentError, /control event carries no payload or block/)
    end
  end

  describe 'kind classification (the queue rules read these)' do
    # ONE table, ONE taxonomy: SHAPES IS the kind list, and the shape a kind
    # carries decides what the worker does with it - run it, or hold it.
    # A held value must never keep a turn open (MainLoop#drain_finished?).
    it 'the shape table IS the kind list' do
      expect(described_class::KINDS).to eq(described_class::SHAPES.keys)
    end

    it 'every kind has exactly one shape, and only a text submit names a turn' do
      described_class::SHAPES.each do |kind, shape|
        expect(%i[text value block none]).to include(shape), "#{kind} has shape #{shape.inspect}"
        expect(kind == :submit).to eq(shape == :text), "#{kind}: only a submit carries text"
      end
      expect(described_class::SHAPES[:deliver]).to eq(:value)
      expect(described_class::SHAPES.slice(:compact, :retry).values).to eq(%i[block block])
      expect(described_class::SHAPES.slice(:stop, :shutdown).values).to eq(%i[none none])
    end

    # A round the run loop posted for a job it started: a block round, and the
    # job's worker runs it as a turn (Worker#dispatch).
    it 'a task round is a block kind' do
      expect(described_class::SHAPES[:task]).to eq(:block)
    end

    # The idle relay round (a job answering a peer while it has no live turn)
    # is a BLOCK kind, not a :deliver: a :deliver must carry the delivered
    # VALUE, and a relay round carries none.
    it 'a relay round is a block kind, so it carries no payload' do
      expect(described_class::SHAPES[:relay]).to eq(:block)
      expect { described_class.build(kind: :relay, job_id: 0) }
        .to raise_error(ArgumentError, /needs a block/)
    end
  end
end
