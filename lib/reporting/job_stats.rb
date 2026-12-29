# frozen_string_literal: true

require_relative "../worker"
require_relative "../llm/usage_stats"

# The job's reported stats surface (#588): the turn-stats report a finished or
# aborted turn emits, the generation rate and wait lines the spinner reads, and
# the context indicator. One instance per TurnEngine, built by TurnEngine#initialize;
# the engine's stats verbs delegate here. It owns no state: it reads the
# engine's collaborators (TurnStats, RequestLog, ContextLines) LIVE through
# +owner+, so construction order does not matter.
module Reporting
  class JobStats
    def initialize(owner)
      @owner = owner
    end

    # A turn that died mid-loop still reports what it did. The report is the DATA of a
    # :stats note ({ label:, message: }); rendering it is the sink's job.
    def aborted_turn_stats_line(job_id)
      snapshot = aborted_turn_stats
      return nil if snapshot.nil? || snapshot[:job_id] != job_id

      stats_line(snapshot)
    end

    def emit_stats(stats)
      line = stats_line(stats)
      return nil if line.nil?

      Worker.emit(:stats, origin: :turn_engine, content: line)
    end

    # CommandHandler#report_turn_error reads an aborted turn through the
    # TurnStats object the turn wrote.
    def aborted_turn_stats
      @owner.turn_stats.aborted(@owner.session_manager.job_id)
    end

    # An aborted turn reports answered-over-sent iterations only: token and
    # performance figures would describe requests that never returned.
    # The note is stated as DATA ({ label:, message: }): the bracket and the leading
    # indent are UI::Renderer's pattern, not this string's (issue #146 - a sink that is
    # not a fixed-width terminal cannot recover them from a baked "  [..]").
    def stats_line(stats)
      return nil if stats.nil?

      elapsed = stats[:elapsed_seconds]
      usage   = stats[:usage]
      aborted = stats[:pending_iteration]
      iters   = stats[:iterations]
      iteration_part =
        if aborted
          "🔄 #{iters} of #{aborted} iterations answered"
        else
          "🔄 #{iters} iteration#{'s' if iters != 1}"
        end

      parts = ["⏱ #{format_elapsed(elapsed)}", iteration_part]
      unless aborted
        tokens = "#{usage[:prompt_tokens]}→#{usage[:completion_tokens]}"
        parts << "📊 #{tokens} tokens (#{usage[:total_tokens]} total)"
        perf = LLM::UsageStats.performance_parts(stats[:performance])
        parts << "⚡ #{perf.join(' | ')}" unless perf.empty?
      end

      ctx = context_indicator
      parts << ctx if ctx

      { label: "turn", message: parts.join(" | ") }
    end

    def format_elapsed(seconds)
      s = seconds.to_f
      return "#{s.round(2)}s" if s < 60

      mins = (s / 60).floor
      secs = format("%05.2f", s - (mins * 60)).sub(".", ",")
      "#{mins}m #{secs}s"
    end

    # A live rate is '~' (estimated from stream chars); a "(last)" rate is the
    # previous request's own measurement, never the in-flight request's number.
    def request_wait_suffix
      -> { @owner.request_log.wait_line(->(pad: false) { last_rate_segment(pad:) }) }
    end

    # A tool wait carries NO rate: nothing is in flight, so there is no speed.
    def tool_wait_suffix
      -> { @owner.request_log.tool_wait_line }
    end

    # pad gives the spinner a width-stable number; a log line reads it unpadded.
    def last_rate_segment(pad: false)
      @owner.turn_stats.rate_segment(pad:)
    end

    def record_last_rate(usage, seconds)
      @owner.turn_stats.record_rate(usage, seconds)
    end

    # A model switch changes the server, so the old rate describes nothing here.
    def forget_last_rate
      @owner.turn_stats.forget_rate
    end

    # The context text is ContextLines' (issue #582); these are the entry points
    # the UI, the stats line and SessionManager reach through the engine.
    def context_indicator
      @owner.context_lines.indicator
    end

    def context_indicator_live(messages = nil)
      @owner.context_lines.live(messages)
    end

    def context_usage
      @owner.context_lines.usage(@owner.compact_trigger_tokens)
    end
  end
end
