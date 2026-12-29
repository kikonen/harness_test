# frozen_string_literal: true

require_relative "../badges"
require_relative "renderer"
require_relative "spinner"

module UI
  # The run's status line: the spinner and the frames drawn on it. ONE line,
  # three modes - the dialog's own frame while a dialog is being served, the
  # turn's spinner while the shown job is in a round, the idle prompt line
  # re-drawn as a frame otherwise. The loop draws it every tick and hands the
  # row to its prints; the line is never printed twice.
  #
  # The dynamic reads - which job is shown, its worker, the dialog being
  # served, the dialogs waiting behind it - go through the duck-typed +owner+
  # (the loop itself), so every frame re-reads them live, the way the loop's
  # own class methods used to. The stable collaborators (ui, settings,
  # registry) are injected. The shape is console-only by design: an ACP-only
  # frontend gets its own line, and this module is one place to re-home.
  class StatusLine
    DEFAULT_MESSAGE = "Working"
    # The idle status line is the PROMPT line re-drawn as a live line: the glyph is
    # fixed (no animation) and there is no turn clock, because both describe a
    # round that is not running. The suffix is the run's own modeline.
    IDLE_GLYPH = "\u2022"
    # The dialog mode's glyph: the run waits on a HUMAN answer, so the line is a
    # fixed glyph like the idle frame's, not the working animation's.
    DIALOG_GLYPH = "\u25c9"

    def initialize(owner:, ui:, settings:, registry:)
      @owner    = owner
      @ui       = ui
      @settings = settings
      @registry = registry
      @spinner  = nil
    end

    # The idle prompt line (moved out of CLI, issue #286): a bracketed model name
    # (effort inside it) then the posture tags, then the context indicator on the
    # SAME line. The posture tags come from the SAME builder the spinner badge uses,
    # so consent and streaming cannot read differently in the two places. The line
    # is RETURNED, never printed: the loop draws it as its status line and prints it
    # only when the editor takes the line over. The job tag is on it whether or not
    # the job has an engine yet - it names WHICH job the next prompt goes to.
    def modeline_text
      turn_engine = owner.shown_job&.turn_engine
      tags = [Badges.job_tag(owner.shown_job, peers: active_agent_count)].compact

      if turn_engine
        manager = turn_engine.session_manager
        profile = manager&.active_profile_name
        effort  = manager&.param_overrides&.reasoning_effort_display
        tags.unshift("[#{profile ? "#{profile} (#{effort})" : effort}]")
        badge   = Badges.mode_badge(turn_engine)
        tags   << badge if badge
        retry_tag = Badges.retry_badge(owner.shown_job)
        tags     << retry_tag if retry_tag
      end

      prefix = "#{tags.join(' ')} > "
      ctx = turn_engine&.context_indicator
      ctx ? "#{ctx} #{prefix}" : prefix
    end

    def ensure_spinner_running
      return if visible_spinner

      install_spinner
    end

    # The TURN's line: the animation glyph, the turn's elapsed clock and a badge
    # naming the job plus the posture tags. Built fresh rather than re-pointed,
    # because the idle frame's glyph/clock/badge are not a turn's and a spinner
    # rebuilt from the buffer replays the recorded :spinner_detail.
    def install_spinner
      detail  = owner.shown_job.buffer.latest_head(:spinner_detail)&.content || {}
      spinner = UI::Spinner.new(
        detail[:message] || DEFAULT_MESSAGE,
        detail[:suffix],
        ui: @ui)
      spinner.badge = lambda do
        Badges.turn_badge(
          job: owner.shown_job,
          turn_engine: owner.worker.turn_engine,
          peers: active_agent_count)
      end
      spinner.elapsed = -> { owner.worker.elapsed_label }
      # A dialog waiting on the user is flagged on EVERY frame that is not the
      # dialog's own: the turn frame is where the field report saw it missing
      # (issue #753).
      spinner.alert = -> { action_needed_alert }
      spinner.start
      @spinner = spinner
    end

    # The idle frame IS the prompt line: the glyph, then the run's modeline text as
    # the suffix, plus a brief count of the jobs working elsewhere. The modeline is
    # asked to CAPTURE rather than print, so the frame replaces the line instead of
    # printing a second one above it.
    def ensure_idle_spinner_running
      ensure_spinner_running
      return unless visible_spinner

      visible_spinner.glyph = IDLE_GLYPH
      visible_spinner.bare  = true
      visible_spinner.elapsed = nil
      visible_spinner.badge = nil
      visible_spinner.alert = -> { action_needed_alert }
      visible_spinner.update_detail(
        message: idle_spinner_message,
        suffix: modeline_text.rstrip)
    end

    # The idle line's message: empty when nothing else is running, so the frame is
    # the prompt line alone; otherwise a brief count of the background work. A
    # dialog waiting on the user is NOT one of these: it is the action-needed
    # marker's to announce, loudly (#action_needed_alert).
    def idle_spinner_message
      busy = @registry.jobs.count { |job| job != owner.shown_job && job.running? }
      busy.positive? ? "#{busy} background job(s) working" : ""
    end

    # The dialog frame: the ask's title, the SHOWN job's tag (the status line's
    # job tag names the shown job in EVERY frame - the asking job is named on the
    # dialog head and by /dialog) and a count of the dialogs held behind it. The
    # dialog is a MODE of the loop like the turn and idle frames.
    def ensure_dialog_spinner_running
      ensure_spinner_running
      return unless visible_spinner

      visible_spinner.glyph = DIALOG_GLYPH
      visible_spinner.bare  = true
      visible_spinner.elapsed = nil
      visible_spinner.badge = dialog_spinner_badge
      # The dialog is already on screen - this frame NAMES it - so the marker would
      # only repeat what the user is looking at. What waits BEHIND it stays on the
      # badge, which is the count this frame owns.
      visible_spinner.alert = nil
      visible_spinner.update_detail(
        message: dialog_spinner_message,
        suffix: Badges.job_tag(owner.shown_job, peers: active_agent_count))
    end

    def dialog_spinner_message
      title = owner.dialog_title(owner.active_dialog[:dialog])
      title.empty? ? "dialog" : "dialog: #{title}"
    end

    def dialog_spinner_badge
      # The head is on screen; the badge counts what waits BEHIND it (#778). The
      # count is the part NOT on screen, so it carries the alert hue (#785).
      count = owner.dialogs.size - 1
      return nil unless count.positive?

      paint_dialog_alert("[#{count} dialog(s) waiting]")
    end

    # How many OTHER live agents the run has (issue #680): every registry job
    # that is not the shown one and not finished - working peers, idle open
    # conversable peers, live /jobs additions. The badge shows this as +N next
    # to the shown job's id; a finished one-off researcher stops counting.
    def active_agent_count
      shown = owner.shown_job
      @registry.jobs.count { |job| job != shown && !job.finished? }
    end

    # Dialogs a PERSON has to answer (issue #753): every job blocked on a dialog
    # request, less the one being served right now - that one is on screen as the
    # dialog frame. Keyed on the dialog KIND, not on #awaiting?: a request no
    # human is part of must not raise the marker.
    def outstanding_dialog_count
      served = owner.active_dialog ? 1 : 0

      [@registry.jobs.count(&:awaiting_dialog?) - served, 0].max
    end

    # The action-needed marker: the count in the palette's dialog-alert hue, nil
    # when nothing waits. The spinner draws it as a segment of its own with a glyph
    # of its own, so a narrow terminal truncates the message before it rather than
    # losing it with the suffix. The palette is resolved per call like every other
    # line, so a mid-session /palette switch reaches the next frame.
    def action_needed_alert
      count = outstanding_dialog_count
      return nil if count.zero?

      text = count == 1 ? "! 1 dialog needs input (/dialog)" :
                          "! #{count} dialogs need input (/dialog)"
      paint_dialog_alert(text)
    end

    # The dialog-alert hue on one text, resolved per call like every other line
    # so a /palette switch reaches the next frame; a palette-less sink carries it as-is.
    def paint_dialog_alert(text)
      palette = UI::Renderer.palette_for(ui: @ui, settings: @settings)
      palette ? palette.paint(:dialog_alert, text) : text
    end

    # The loop's spinner (nil before first tick); a test or caller may install one.
    attr_reader :spinner

    def spinner=(value)
      @spinner = value
    end

    def visible_spinner
      @spinner if @spinner&.running?
    end

    def clear_spinner
      return unless @spinner

      @spinner.clear_line if @spinner.running?
      @spinner.stop
      @spinner = nil
    end

    # Erase the status line and leave the spinner running: its next frame redraws
    # the line once the output is through, so the animation does not restart.
    def erase_status_line
      visible_spinner&.clear_line
    end

    # The rule is the SHOWN JOB's state, not the queue's: a shown job whose worker
    # is in a round is working, so its spinner must be visible even while its own
    # queued work still fills a queue (issue #286: gating this on an empty inbox
    # left a submitted /compact or /retry with no spinner at all, because the
    # round's own work leaves the queue only when the wait is over). The registry
    # inbox is never consulted: a BACKGROUND job's events fill it constantly, which
    # would make an IDLE shown job's spinner flash on and off.
    def show_spinner_if_waiting
      # The rule is the SHOWN JOB's state - but a job a tick found live with no
      # worker of its own is a resumed pseudo-turn, not work: rendering a spinner
      # for it is what froze the line at "Working..." on a resumed run.
      return unless owner.shown_job.running? && !owner.shown_job.worker.nil?

      ensure_spinner_running
      visible_spinner&.render!
    end

    # The run is ALWAYS in spinner mode (owner rule, issue #286): every tick draws
    # one status line, an idle foreground included. While a dialog is being served
    # the line is the dialog's own frame; while the shown job is in a round it is
    # that turn's own spinner (message and elapsed clock, re-pointed by
    # :spinner_detail); while it idles the line names the run's state and how
    # many jobs work in the background.
    def render_status_line(live)
      # The dialog frame WINS over both other frames: while a dialog is being
      # served the run waits on a human answer, whatever the shown job's
      # state. The mode's status line is redrawn every tick like the others.
      if owner.active_dialog
        ensure_dialog_spinner_running
        visible_spinner&.render!
        return
      end

      if live
        # An idle frame is not a turn's spinner: erase the line it drew and build
        # the turn's own. The erase belongs HERE, at the idle-to-turn transition,
        # and not at the top of every tick - clearing an idle frame each tick
        # rebuilt the idle line each tick and left it barely visible.
        if visible_spinner&.bare
          clear_spinner
          install_spinner
        end
        show_spinner_if_waiting
        return
      end

      ensure_idle_spinner_running
      visible_spinner&.render!
    end

    private

    attr_reader :owner
  end
end
