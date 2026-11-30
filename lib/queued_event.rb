# frozen_string_literal: true

# A queued event: the unit of work a job's EventQueue carries (issue #286,
# doc/unified_loop_design.md). It is a PORO - kind + payload or kind + block -
# so the queue can reason about it: kind drives admission, ordering, override
# and discard rules; nothing can be reasoned about a bare Ruby block, which is
# why a block rides INSIDE this value instead of being the item itself.
#
# Two shapes:
# - payload kinds are pipeline verbs whose payload carries the text
#   (:prompt, :note); the worker decides what a submit becomes from its own
#   state (idle or running), so the queue has no note rule;
# - block kinds are sender-owned behaviour (:compact, :retry): the sender
#   states WHAT to do, the worker decides WHEN it is legal to do it.
class QueuedEvent
  # Pipeline verbs: the payload carries the text.
  # A :prompt and a :note are the SAME submit - one verb - and what either one
  # becomes is the worker's decision read from its own state (idle or running).
  PAYLOAD_KINDS = %i[prompt note].freeze
  # Control verbs: end-of-work signals, no payload, no block.
  CONTROL_KINDS = %i[stop shutdown].freeze
  # Sender-owned behaviour: the block carries it.
  BLOCK_KINDS = %i[compact retry].freeze
  # Delivery verbs: a value delivered to the job (a dialog answer, a finished
  # dependency's result); the payload carries the value.
  DELIVER_KINDS = %i[deliver].freeze

  # What a worker RUNS rather than holds: a turn, a block, or a control signal.
  # A held value (:note, :deliver) is not in this list - it waits for its claim
  # point and never keeps a turn open.
  ROUND_KINDS = %i[prompt compact retry stop shutdown].freeze
  # What a worker HOLDS for a claim point: the turn's request boundary, the
  # reply point, or Job#take_value.
  VALUE_KINDS = %i[note deliver].freeze

  KINDS = (PAYLOAD_KINDS + CONTROL_KINDS + BLOCK_KINDS + DELIVER_KINDS).freeze

  Event = Struct.new(:kind, :job_id, :payload, :block, keyword_init: true) do
    def payload_kind?
      PAYLOAD_KINDS.include?(kind)
    end

    def deliver_kind?
      DELIVER_KINDS.include?(kind)
    end

    def control_kind?
      CONTROL_KINDS.include?(kind)
    end

    def block_kind?
      BLOCK_KINDS.include?(kind)
    end
  end

  # One queued event. The shape rules are the queue's contract: a payload kind
  # carries text, a block kind carries a Proc, a control kind carries neither.
  # A block kind given a non-Proc (or a payload kind given no text) is a
  # programming error, raised here rather than discovered at dispatch time.
  def self.build(kind:, job_id:, payload: nil, block: nil)
    unless KINDS.include?(kind)
      raise ArgumentError, "unknown queued event kind #{kind.inspect}"
    end

    if payload_kind?(kind) && payload.to_s.strip.empty?
      raise ArgumentError, "a :#{kind} event needs payload text"
    end

    if block_kind?(kind) && !block.is_a?(Proc)
      raise ArgumentError, "a :#{kind} event needs a block"
    end

    if control_kind?(kind) && (!payload.nil? || !block.nil?)
      raise ArgumentError, "a :#{kind} control event carries no payload or block"
    end

    Event.new(kind:, job_id:, payload:, block:)
  end

  def self.payload_kind?(kind)
    PAYLOAD_KINDS.include?(kind)
  end

  def self.block_kind?(kind)
    BLOCK_KINDS.include?(kind)
  end

  def self.control_kind?(kind)
    CONTROL_KINDS.include?(kind)
  end
end
