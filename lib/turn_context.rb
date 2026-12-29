# frozen_string_literal: true

require_relative "llm/usage_stats"

# The state one turn needs, handed to TurnRunner at construction and nothing
# else (issue #582): TurnEngine#build_turn_context assembles it from the objects
# the run owns, so the turn loop never names TurnEngine. Every value below is a
# collaborator the turn may call directly - no callable standing in for a
# TurnEngine method. What the turn learns goes back through #finish_stats /
# #record_rate and its return value.
class TurnContext
  EMPTY_USAGE = { prompt_tokens: 0, completion_tokens: 0, total_tokens: 0 }.freeze

  # Consecutive-call thresholds: warn (inject a stop message), then break.
  TOOL_LOOP_WARN_THRESHOLD = 30
  # After this many consecutive tool-call iterations, force-break and return whatever we have
  TOOL_LOOP_HARD_LIMIT = 50

  # Fed back to the model when it wrote a tool call as text the harness could
  # not run, so it re-issues it instead of the failure only reaching the user
  UNSOLVED_TEXT_CALL_FEEDBACK = "Your previous message contained a tool call the " \
    "harness could not run (its tool name matched no registered tool), so NO tool " \
    "was executed. Re-issue it as a structured tool call using the exact name of a " \
    "registered tool, or answer directly in plain text if you do not need a tool."

  # What a call an interrupted round never let run is answered with: the chain is
  # closed before it is sent, so the model learns what happened to the call instead
  # of reading a conversation that ends mid-call (#792). Three readings, because
  # "did this call run?" is not one answer (#813): a call the runner had started DID
  # run, the rest of its batch never reached a tool, and a chain restored after a
  # hard kill records neither - so no note claims more than the record supports.
  OPEN_CALL_SKIPPED = "not run - the round was interrupted before this call ran"
  OPEN_CALL_RAN = "was running when the round was interrupted - it may have had " \
    "side effects, so check its effect before re-issuing it"
  OPEN_CALL_UNKNOWN = "the round was interrupted before this call's result arrived " \
    "- whether it ran is unknown, so do not assume it had no effect"

  # Handed to Session#close_unanswered_calls, which picks per call: :ran for a call
  # the runner had started, :skipped for one the interrupt never let reach a tool,
  # :unknown when nothing records which.
  OPEN_CALL_NOTES = {
    ran: OPEN_CALL_RAN,
    skipped: OPEN_CALL_SKIPPED,
    unknown: OPEN_CALL_UNKNOWN
  }.freeze

  attr_reader :session,
    :session_manager,
    :logger,
    :tool_calls,
    :ports,
    :delivery,
    :max_tool_iterations,
    :stream_source,
    :turn_stats,
    :request_log

  def initialize(session:, session_manager:, logger:, tool_calls:, ports:,
                 delivery:, max_tool_iterations:, stream_source:,
                 turn_stats:, request_log:)
    @session             = session
    @session_manager     = session_manager
    @logger              = logger
    @tool_calls          = tool_calls
    @ports               = ports
    @delivery            = delivery
    @max_tool_iterations = max_tool_iterations
    @stream_source       = stream_source
    @turn_stats          = turn_stats
    @request_log         = request_log
  end

  # Each request announces its own wait, so an earlier re-point (an
  # in-loop compaction) cannot outlive it.
  def announce_request
    @session_manager.request_spinner_detail
  end

  # Before the request leaves: an aborted turn needs to know which one died.
  def open_stats(iteration:, answered:, usage:)
    @turn_stats.open(iteration:, answered:, usage:)
  end

  def finish_stats(iteration:, usage:, prompt_tokens:, performance:)
    @turn_stats.close(
      iteration:,
      usage:,
      prompt_tokens:,
      performance:)
  end

  # The request's own clock and counts, never stats[:elapsed_seconds] (the
  # TURN's time, tool execution included).
  def record_rate(usage)
    @turn_stats.record_rate(usage, @request_log.seconds)
  end

  def performance_snapshot(usage)
    LLM::UsageStats.performance_snapshot(usage)
  end

  # The ONE chain of a request: the repair below and what leaves the door read the
  # same array, so neither can repair a copy nobody sends.
  def request_chain
    # EVERY request passes here, so this is where a chain an interrupted round
    # left open is closed: calls with no result beside them take a note, written
    # into the session's chain so the next save carries it too (#792). Which note
    # each takes comes from what the runner remembers of the batch (#813).
    closed = @session.close_unanswered_calls(
      notes: OPEN_CALL_NOTES,
      started: @tool_calls.started_call_ids)
    if closed.positive?
      @logger.info "closed #{closed} tool call(s) an interrupted round left open"
      # The record is spent once the chain answers those calls: a later round that
      # reuses a call id must not inherit this batch's "it ran" (#813).
      @tool_calls.clear_started_calls
    end

    # A SOURCE, not a value: the posture is read once per REQUEST, so a /stream
    # toggle or a /jobs switch mid-turn reaches the next request of the same turn
    # (doc/streaming_design.md, "The posture is read PER REQUEST").
    # The request body is HASHES: the chain's Messages are serialized at the
    # boundary, so the backends keep seeing the shape they always did.
    @request_log.chat(@session.chain.to_h_array, stream: @stream_source.call)
  end
end
