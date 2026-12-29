# frozen_string_literal: true

require_relative "../command"

module Commands
  # /compact - compact the session (summarize conversation to free context).
  #
  # issue #253: the summary is an LLM round, so it MUST run on a worker thread
  # like any other prompt (same bug class as issue #235). Running it
  # synchronously on the main thread broke the single-thread I/O rule
  # (issue #40): the compaction spinner was never driven and any dialog
  # blocked the console - the log moved while the console looked stuck.
  # Output lines go through Reporting#emit_line (the event queue), never
  # straight to the stream.
  class CompactCommand < Command
    HELP = CommandHelp.new(
      usage: "compact",
      summary: "Summarize the conversation to free context window space (an " \
               "LLM round: reports the message and context size before/after)",
      group: :session,
      see_also: %w[ctx session conversation])

    # /compact IS a request of its own: it submits a :compact round and the loop
    # drains it, so the spinner starts and the summary runs now. It is not
    # mid-turn_safe? - a live turn owns its worker, and deferring the work to
    # "the model's next request" meant a /compact could sit unserviced for the
    # rest of a turn and never show its own wait (issue #286).
    def self.mid_turn_safe? = false

    def handle(_args)
      turn_engine = foreground_turn_engine
      submit_turn(
        kind: :compact,
        job_id: registry.foreground_job.id,
        block: -> { emit_compaction(turn_engine.session_manager.compact_session) })
    end
  end
end
