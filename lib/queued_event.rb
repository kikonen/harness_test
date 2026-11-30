# frozen_string_literal: true

# A queued event: the unit of work a job's EventQueue carries (issue #286,
# doc/unified_loop_design.md). It is a PORO - kind + payload or kind + block -
# so the queue can reason about it: kind drives admission, ordering, override
# and discard rules; nothing can be reasoned about a bare Ruby block, which is
# why a block rides INSIDE this value instead of being the item itself.
#
# ONE taxonomy (owner rule, issue #286): every kind is either RUN by the worker
# or HELD by it for a claim point. The queue has no note rule and no second
# grouping - a :prompt and a :note are the same submit, and what either one
# becomes is the worker's decision read from its own state (idle or running).
class QueuedEvent
  # The ONE kind table: each kind and the shape it must carry. A kind not in
  # this table is unknown, so this table IS the kind list.
  #   :text  - a submit the user named; the payload carries the text
  #   :value - a value delivered to the job (a dialog answer, a finished
  #            dependency's result, a steering note); the payload carries it
  #   :block - sender-owned behaviour; the block carries it
  #   :none  - a control signal; carries neither payload nor block
  SHAPES = {
    prompt: :text,
    note: :value,
    deliver: :value,
    compact: :block,
    retry: :block,
    stop: :none,
    shutdown: :none
  }.freeze

  KINDS = SHAPES.keys.freeze

  # What a worker RUNS: a turn, a sender-owned block, or a control signal. A
  # held value waits for its claim point and never keeps a turn open.
  ROUND_KINDS = SHAPES.select { |_kind, shape| shape != :value }.keys.freeze
  # What a worker HOLDS for a claim point: the turn's request boundary, the
  # reply point of Worker#request, or Job#take_value.
  VALUE_KINDS = SHAPES.select { |_kind, shape| shape == :value }.keys.freeze

  # Control signals and sender-owned blocks, read by the queue's own rules
  # (discard-up-to-:stop, and the block window a claim point runs).
  CONTROL_KINDS = SHAPES.select { |_kind, shape| shape == :none }.keys.freeze
  BLOCK_KINDS = SHAPES.select { |_kind, shape| shape == :block }.keys.freeze

  Event = Struct.new(:kind, :job_id, :payload, :block, keyword_init: true) do
    def control_kind?
      CONTROL_KINDS.include?(kind)
    end

    def block_kind?
      BLOCK_KINDS.include?(kind)
    end

    def value_kind?
      VALUE_KINDS.include?(kind)
    end
  end

  # One queued event. The shape a kind carries is its contract: a kind given
  # the wrong shape is a programming error, raised here rather than discovered
  # at dispatch time.
  # A :deliver payload may legitimately BE nil (a job that finishes with no
  # result still answers its requester), so a value kind is checked for the
  # payload being SUPPLIED, not for it being non-nil.
  MISSING = Object.new.freeze

  def self.build(kind:, job_id:, payload: MISSING, block: nil)
    shape = SHAPES[kind]
    raise ArgumentError, "unknown queued event kind #{kind.inspect}" if shape.nil?

    case shape
    when :text
      if payload.equal?(MISSING) || payload.to_s.strip.empty?
        raise ArgumentError, "a :#{kind} event needs payload text"
      end
    when :value
      if payload.equal?(MISSING)
        raise ArgumentError, "a :#{kind} event needs a payload value"
      end
    when :block
      raise ArgumentError, "a :#{kind} event needs a block" unless block.is_a?(Proc)
    when :none
      if !payload.equal?(MISSING) || !block.nil?
        raise ArgumentError, "a :#{kind} control event carries no payload or block"
      end
    end

    Event.new(kind:, job_id:, payload: payload.equal?(MISSING) ? nil : payload, block:)
  end

  def self.shape_of(kind)
    SHAPES[kind]
  end

  def self.block_kind?(kind)
    BLOCK_KINDS.include?(kind)
  end

  def self.control_kind?(kind)
    CONTROL_KINDS.include?(kind)
  end
end
