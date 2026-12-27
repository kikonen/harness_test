# frozen_string_literal: true

require_relative "worker"
require_relative "tool"
require_relative "llm/usage_stats"

# Shared console-reporting mixin for the run's LLM-round hosts (issue #235):
# CommandHandler (direct prompts) and the Command subclasses that drive a round
# (/retry issue #235, /compact issue #253). The includer must expose #ui and
# #settings; a host that starts a round submits it to the run loop's worker
# (Command#submit_turn / CommandHandler#submit_turn). Without this, Worker.emit
# events (spinner, response lines) are silently dropped and any dialog blocks
# the console - the log moves but the
# console looks stuck. An error line states the painted :error role, so the
# label and color belong to UI::Renderer and not to this emitter (#469).
module Reporting
  # Issue #286: the JobRegistry the RUN owns is the home of the run record, so
  # main-thread reports land in its buffers. The host's registry is never nil:
  # every Reporting host (Command, CommandHandler) is built by the run with it.
  attr_accessor :registry

  # The run's single SystemSaver (issue #548): the /save command's writer of the
  # whole layered system, passed down from the run owner like the registry.
  attr_accessor :system_saver

  # Console line emitted from INSIDE a round. A worker thread must never
  # write to a stream (single-thread I/O rule, issue #40), so the line goes
  # as the :text role through the one router, #status_event - the only place that
  # asks for the active worker.
  def emit_line(text)
    status_event(:text, text, "command")
  end

  # Main-thread counterpart to Tool.push_status. A command runs on the main
  # thread with no active worker, so there is no outbox to carry a typed event:
  # the role is rendered to the console directly through the SAME UI::Renderer
  # the drain loop and CommandRunner use, painted with the palette the SINK owns
  # (#466 - the emitter states the role, never the label or a color). Inside a
  # worker it defers to Tool.push_status so the line lands on the outbox and the
  # OutputBuffer record stays pattern-free (issue #146).
  def emit_status(label:, verdict:, message:)
    status_event(Tool.status_type(verdict), message, label)
  end

  # Emit a plain labeled role (:warn, :error, :system ...). The renderer adds
  # the label; the emitter states only the role and content (#146). A :note may
  # take an ARRAY of paragraphs: they become ONE event whose content is the
  # paragraphs newline-joined, so a contiguous run of report prose is a single
  # note block the renderer lays out as a whole.
  def emit_role(role, content, origin: nil)
    status_event(role, content, origin)
  end

  # The before/after report a /compact round produces (issue #70 / #93: message
  # AND context size before/after - message count alone is misleading). Shared
  # by CompactCommand and the worker's :compact mini-turn (issue #286 step 3)
  # so both emit the same lines from inside a round.
  def emit_compaction(result)
    emit_line(
      "Session compacted: #{result[:before]} messages -> " \
        "#{result[:after]} messages (#{result[:retained]} recent retained).")
    if result[:context_before] && result[:context_line]
      emit_line "  #{result[:context_before]} -> #{result[:context_line]}"
    end
    emit_line ""
    emit_line "Summary:"
    emit_line result[:summary]
    emit_line ""
  end

  # Emit a structured list/table report (issue #474). The emitter states the
  # DATA - title, kind, columns and per-item field values - never a fused row
  # string, so the durable record and a future remote sink carry the fields
  # themselves (#146). UI::Renderer owns the row shape. Main-thread only (a
  # slash command runs with no active worker); the payload is recorded so resume
  # replay redraws the structure, not a pre-rendered string.
  # :empty names the placeholder line the renderer draws when items is empty (a
  # context-aware "no live jobs" instead of the default "(none)").
  def emit_list(title:, items:, columns: nil, kind: :bullet,
                footer: nil, gap: false, empty: nil, origin: nil)
    payload = {
      title:,
      kind:,
      columns: Array(columns),
      items:,
      footer: Array(footer),
      gap:,
      empty:
    }
    ui.puts(main_thread_renderer.line(type: :list, content: payload))
    if registry
      registry.record_report_output(type: :list, content: payload, origin:)
    end
  end

  private

  # Route a typed role to the right sink: a live worker carries it as an event
  # (rendered by the drain loop with the harness palette), the main thread
  # renders it with the SINK palette so a non-terminal sink stays plain.
  def status_event(role, content, origin)
    type = role.to_sym
    # A note stated as DATA (a Hash { label:, message: }) rides to the renderer intact;
    # only an Array of paragraphs is joined here.
    text = content.is_a?(Array) ? content.join("\n") : content
    text = text.to_s unless text.is_a?(Hash)
    worker = Worker.current
    if worker
      worker.push_event(type:, origin: origin&.to_s, content: text)
    else
      line = main_thread_renderer.line(type:, content: text, origin:)
      ui.puts(line)
      # :body is the one main-thread role whose RECORD is the raw text, not the
      # printed line, so a replay redraws it through the renderer (#146).
      if type == :body && registry
        registry.record_report_output(type: :body, origin:, content: text)
      end
    end
  end

  def main_thread_renderer
    # Palette and table width are the run's settings (#286): every Reporting host
    # (Command, CommandHandler) carries settings, so no harness fallback here.
    UI::Renderer.new(
      palette: UI::Renderer.palette_for(ui:, settings:),
      ui:,
      markdown_max_width: settings&.markdown_max_width)
  end
end

# -- Reporting::JobStats ---------------------------------------------------
#
# The job's reported stats surface (#588): the turn-stats report a finished or
# aborted turn emits, the generation rate and wait lines the spinner reads, and
# the context indicator. One instance per Harness, built by Harness#initialize;
# the harness's stats verbs delegate here. It owns no state: it reads the
# harness's collaborators (TurnStats, RequestLog, ContextLines) LIVE through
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

      Worker.emit(:stats, origin: :harness, content: line)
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
    # the UI, the stats line and SessionManager reach through the harness.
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
