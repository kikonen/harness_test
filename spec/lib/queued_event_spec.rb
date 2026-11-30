# frozen_string_literal: true

require 'queued_event'

# QueuedEvent: the PORO a job's EventQueue carries (issue #286 step 1). These
# specs pin the shape contract only - the queue rules live in EventQueue's own
# spec.
RSpec.describe QueuedEvent do
  describe 'shape contract' do
    it 'a named turn carries its text and is RUN, not held' do
      ev = described_class.build(kind: :prompt, job_id: 3, payload: 'hello')

      expect(ev.kind).to eq(:prompt)
      expect(ev.job_id).to eq(3)
      expect(ev.payload).to eq('hello')
      expect(ev.block).to be_nil
      expect(ev).not_to be_value_kind
      expect(ev).not_to be_block_kind
      expect(ev).not_to be_control_kind
    end

    # A note is the same submit as a prompt, held as a value: the shape it
    # carries is a payload, and it is never RUN.
    it 'a held value carries its payload' do
      ev = described_class.build(kind: :note, job_id: 3, payload: 'steer')

      expect(ev).to be_value_kind
      expect(ev.payload).to eq('steer')
    end

    it 'a control kind carries neither payload nor block' do
      ev = described_class.build(kind: :stop, job_id: 0)

      expect(ev).to be_control_kind
      expect(ev.payload).to be_nil
      expect(ev.block).to be_nil
    end

    it 'a block kind carries the sender-owned Proc' do
      blk = -> { :work }
      ev = described_class.build(kind: :compact, job_id: 1, block: blk)

      expect(ev).to be_block_kind
      expect(ev.block).to equal(blk)
      expect(ev.payload).to be_nil
    end
  end

  describe 'rejected shapes (programming errors, not runtime surprises)' do
    it 'rejects an unknown kind' do
      expect { described_class.build(kind: :frobnicate, job_id: 0) }
        .to raise_error(ArgumentError, /unknown queued event kind/)
    end

    # A :prompt is the submit the user NAMED (text); a :note is the same verb
    # arriving as a held VALUE. Only the named turn demands non-empty text.
    it 'rejects a named turn with no text' do
      expect { described_class.build(kind: :prompt, job_id: 0) }
        .to raise_error(ArgumentError, /:prompt event needs payload text/)
      expect { described_class.build(kind: :prompt, job_id: 0, payload: '  ') }
        .to raise_error(ArgumentError, /:prompt event needs payload text/)
    end

    it 'rejects a held value with no payload' do
      expect { described_class.build(kind: :note, job_id: 0) }
        .to raise_error(ArgumentError, /:note event needs a payload value/)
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
    # ONE table, ONE taxonomy: SHAPES is the kind list, and every kind is
    # either RUN by the worker or HELD by it for a claim point. A held value
    # must never keep a turn open (MainLoop#drain_finished?).
    it 'the shape table IS the kind list, and every kind is run or held' do
      expect(described_class::KINDS).to eq(described_class::SHAPES.keys)

      described_class::KINDS.each do |kind|
        runs = described_class::ROUND_KINDS.include?(kind)
        holds = described_class::VALUE_KINDS.include?(kind)

        expect([runs, holds].count(true)).to eq(1),
          "#{kind} must be either run or held"
        expect(described_class.shape_of(kind) == :value).to eq(holds),
          "#{kind}: the run/hold split must follow the shape table"
      end
      expect(described_class::VALUE_KINDS).to eq(%i[note deliver])
      expect(described_class::ROUND_KINDS).to eq(%i[prompt compact retry stop shutdown])
      expect(described_class::CONTROL_KINDS).to eq(%i[stop shutdown])
      expect(described_class::BLOCK_KINDS).to eq(%i[compact retry])
    end
  end
end
