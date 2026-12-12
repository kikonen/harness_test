# frozen_string_literal: true

# A queued event: the unit of work a job's EventQueue carries (issue #286,
# doc/unified_loop_design.md). It is a PORO - kind + payload or kind + block -
# so the queue can reason about it: kind drives admission, ordering and discard;
# nothing can be reasoned about a bare Ruby block, which is why a block rides
# INSIDE this value instead of being the item itself.
#
# ONE kind for a text submit (owner rule, issue #286): :submit. There is no
# :prompt and no :note. The main thread cannot know - and must not guess -
# whether the worker is idle or mid-turn, so it states only THAT the user
# submitted text. The worker reads its OWN state when the submit arrives and
# decides what it becomes: a turn (idle) or a steering note held for the live
# turn's next request (running). The queue carries no classification lists.
class QueuedEvent
  # The ONE kind table: each kind and the shape it must carry. A kind not in
  # this table is unknown, so this table IS the kind list.
  #   :text  - a text submit from main to the worker (:submit)
  #   :value - a value delivered to the job (a dialog answer, a finished
  #            dependency's result)
  #   :block - sender-owned behaviour; the block carries it
  #   :none  - a control signal; carries neither payload nor block
  SHAPES = {
    submit: :text,
    deliver: :value,
    compact: :block,
    retry: :block,
    # A sender-owned round posted by the run loop for a job it started: the
    # block IS the work and its return value is the round's :done result. The
    # kind is a submit because the job's worker treats it as a turn (dispatch,
    # liveness, drain) - only the block's owner differs.
    task: :block,
    # A round the worker posts for ITSELF to relay a peer message that arrived
    # while the job had no live turn. It is a block kind so the shape contract
    # holds (a :deliver always carries a VALUE - the relay round carries none),
    # and the block is the injection turn.
    relay: :block,
    # A request that THIS job write its own session. It carries nothing: the
    # worker owns the decision of when and how (doc/worker_design.md).
    save: :none,
    stop: :none,
    shutdown: :none
  }.freeze

  KINDS = SHAPES.keys.freeze

  Event = Struct.new(
    :kind,
    :job_id,
    :payload,
    :block,
    :from,
    :correlation,
    keyword_init: true) do
    def shape
      SHAPES.fetch(kind)
    end
  end

  # A :deliver payload may legitimately BE nil (a job that finishes with no
  # result still answers its requester), so a value shape is checked for the
  # payload being SUPPLIED, not for it being non-nil.
  MISSING = Object.new.freeze

  # One queued event. The shape a kind carries is its contract: a kind given
  # the wrong shape is a programming error, raised here rather than discovered
  # at dispatch time.
  # +from+ names the job that SENT a value (nil for a job's own event: a save
  # ask, a stop). +correlation+ is the harness-side reply key - a value that
  # answers a specific ask carries the id that ask was handed. Neither is
  # interpreted here: the queue only carries them (doc/task_model_design.md).
  def self.build(kind:, job_id:, payload: MISSING, block: nil, from: nil,
                 correlation: nil)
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

    Event.new(
      kind:,
      job_id:,
      payload: payload.equal?(MISSING) ? nil : payload,
      block:,
      from:,
      correlation:)
  end
end
