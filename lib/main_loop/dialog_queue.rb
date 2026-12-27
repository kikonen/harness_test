# frozen_string_literal: true

require_relative "../badges"
require_relative "../input_path"
require_relative "../ui/dialog"

# The run's dialogs in ONE priority list: the queue MainLoop serves its dialog
# asks from - who asked, which ask is on screen, and how an ask is announced,
# walked, answered, kept as a draft and abandoned. One instance per loop, built
# by MainLoop#initialize; the loop's dialog verbs delegate here. Design:
# doc/unified_loop_design.md.
class MainLoop
  # One loop's dialog queue and the rules that serve it. +owner+ is the loop:
  # its output verbs (print_line, erase_status_line, clear_spinner), its answer
  # router (answer_request), the busy/peek state (turn_busy?,
  # idle_read_peek_gated?) and the sub-agent context replay stay the loop's;
  # the ui, registry, input path and commands are the loop's stable
  # collaborators, captured once here.
  class DialogQueue
    def initialize(owner)
      @owner = owner
      @ui = owner.ui
      @registry = owner.registry
      @input_path = owner.input_path
      @commands = owner.commands
      # The run's dialogs in ONE priority list (issue #778): the head is the
      # dialog being served - its header is on screen and its answer is collected
      # across ticks so other jobs keep draining (issue #639) - and the rest wait
      # behind it.
      @dialogs = []
    end

    attr_reader :dialogs

    # Queue a dialog BEHIND the one being served AND SAY SO. The queue is loop
    # state the user cannot see, and a held ask that surfaces later - the moment
    # the dialog in front of it closes - reads as a different dialog entirely.
    def hold_dialog(job, dialog)
      @dialogs << dialog_entry(job.id, dialog)
      @owner.print_line(
        @owner.renderer.line(
          type: :note,
          origin: "dialog",
          content: "job ##{job.id} (#{job.kind}) is waiting for your answer - " \
            "held behind the open dialog; /dialog reaches it"))
    end

    # Take an ask as the head of the queue and put it on screen. The answer is
    # collected on later ticks by #service_active_dialog.
    def start_dialog(job_id, dialog)
      @dialogs.unshift(dialog_entry(job_id, dialog))
      present_head
    end

    # The dialog being served: the head of the queue (#dialogs), nil when none is.
    def active_dialog
      @dialogs.first
    end

    # Take the dialog being served off the screen and hand it to the next ask
    # waiting behind it.
    def drop_head
      @dialogs.shift
      present_head
    end

    # Service the active dialog: when input is available (peek-gated like the
    # idle read), read ONE block through the run's ONE input path and route it
    # the way the mode routes every line: a "/command" or "!cmd" goes to the
    # dispatcher and the dialog STAYS open, a bare line is the answer, an editor
    # round-trip keeps its text as the draft, and EOF cancels the dialog - never
    # the run. When the dialog completes, answer the requesting job and present
    # the ask waiting behind it.
    def service_active_dialog
      return unless dialog_input_ready?

      state = active_dialog
      state[:read_now] = false
      job = @registry.job(state[:job_id])
      # The worker is alive but no longer awaiting: the request was answered from
      # elsewhere (abort/stop sent INTERRUPTED_ANSWER). The active dialog is stale.
      if job.nil? || (job.worker&.alive? && !job.awaiting?)
        drop_head
        return
      end

      @owner.clear_spinner
      result = @input_path.read(prefill: state[:draft], prompt: UI::Editor::DIALOG_PROMPT)
      case result.status
      when :eof
        # Ctrl+D dismisses the dialog as a cancel (the note-read rule): the
        # asking job learns the user declined, and the run keeps looping.
        finish_dialog(state[:job_id], UI::Dialog::CANCEL_VALUE)
      when *InputPath::ROUND_TRIP
        state[:draft] = result.text
      when :submitted
        # The dispatcher owns "/command" and "!cmd" lines here too: they run and
        # the dialog stays open. Only a bare line is the answer.
        return if @commands.dispatch(result.text.to_s, live: @owner.turn_busy?) != :text

        done, value = state[:dialog].resolve_choice(result, @ui)
        if done
          finish_dialog(state[:job_id], value)
        else
          state[:draft] = value
        end
      end
    end

    # True while the loop holds a dialog - the one being served or one waiting
    # behind it: the state the dialog mode is in, and what /dialog can report.
    def dialog_waiting?
      !@dialogs.empty?
    end

    # /dialog: BRING THE ASK TO THE USER. It re-prints the header of the dialog
    # being served (the dialog's state is LOOP state, so output scrolling the
    # header away never loses the ask) and lists the ones waiting behind it. That
    # is the route from the status line's action-needed marker to an answer: the
    # marker said a dialog waited and there was no way to reach it (#753).
    def redraw_dialog
      state = active_dialog
      return if state.nil?

      @owner.clear_spinner
      state[:dialog].render_header(@ui)
      list_waiting_dialogs
      request_dialog_read
    end

    # /dialog next|prev: WALK the queue. A positive step sends the dialog being
    # served to the BACK and the next one takes the head; a negative one takes the
    # last and puts it at the front. The list ROTATES, so the order never shifts
    # under the user the way a number would (#778) - and the dialog it displaces
    # keeps its place and its draft. Answers the entry now served, so the command
    # can say so when there is nothing to walk to.
    def rotate_dialog(step)
      return nil if @dialogs.size < 2

      if step.positive?
        @dialogs.push(@dialogs.shift)
      else
        @dialogs.unshift(@dialogs.pop)
      end
      present_head
      list_waiting_dialogs
      request_dialog_read
      @dialogs.first
    end

    # The user asked to answer, so the next tick reads: the dialog stops being a
    # frame the loop draws and becomes the line the user types into. Without it
    # the peek gate holds the loop in spinner mode until a stray keypress lands -
    # and the foreground keeps printing over the console while they look for it.
    def request_dialog_read
      state = active_dialog
      return if state.nil?

      state[:read_now] = true
    end

    # The request belongs to the DIALOG it was made for, so it dies with it: a
    # dialog answered or abandoned never leaves a read waiting for a later one.
    def dialog_read_requested?
      state = active_dialog
      !state.nil? && state[:read_now]
    end

    # A dialog's title trimmed to its first line - the same trim the dialog frame
    # uses, so the frame and the list name an ask the same way.
    def dialog_title(dialog)
      dialog.title.to_s.split("\n").first.to_s.strip
    end

    # Serve a background job's dialog (blocking path for callers that need it):
    # replay what it was doing, then ask the user and route the answer back.
    def escalate_background_dialog(job, dialog)
      job = @registry.job(job) if job.is_a?(Integer)
      return if job.nil? || job.finished?

      @owner.erase_status_line
      @owner.render_sub_agent_context(job)
      @owner.answer_request(job, dialog.perform_direct(ui: @ui))
    end

    private

    # Put the queue's head on screen: what the asking job was doing - unless it is
    # the SHOWN job, whose own work the user is already reading - then the ask's
    # header. EVERY change of head goes through here (a new ask, an answered one,
    # a rotated one, an interrupted one), so the ONE dialog on screen is always
    # the head and there is no state where asks wait with nothing presented (#778).
    def present_head
      state = active_dialog
      return if state.nil?

      job = @registry.job(state[:job_id])
      @owner.erase_status_line
      @owner.render_sub_agent_context(job) if job && !@registry.foreground?(job.id)
      state[:dialog].render_header(@ui)
    end

    # The queue's ONE entry shape (issue #778): who asked and what it asked, plus
    # the two bits of state a SERVED dialog carries - the editor's draft and the
    # request for the next tick to read it. Every entry has all four, which is
    # what lets a dialog rotated off the head keep its draft.
    def dialog_entry(job_id, dialog)
      { job_id:, dialog:, draft: nil, read_now: false }
    end

    # The peek gate for the active dialog: on hosts where stdin can be peeked
    # (raw mode), wait for a keypress before entering the editor read. Elsewhere
    # (tests, Windows) read immediately - same as the idle read on those hosts.
    # An explicit /dialog BYPASSES the gate (#request_dialog_read): waiting for a
    # keypress is what left the user typing at a spinner while their console
    # scrolled, and the ask they came to answer sat behind it.
    def dialog_input_ready?
      return true if dialog_read_requested?

      !@owner.idle_read_peek_gated? || @input_path.pending?
    end

    # A dialog resolved: route the answer to the job that asked, then take it off
    # the screen and present the ask waiting behind it.
    def finish_dialog(job_id, value)
      target = @registry.job(job_id)
      @owner.answer_request(target, value) if target
      drop_head
    end

    # The dialogs waiting BEHIND the one being served, each named by the job that
    # asked AND by what it asked: a bare job tag does not tell the user whether
    # they can answer it.
    def list_waiting_dialogs
      @dialogs.drop(1).each do |pending|
        job = @registry.job(pending[:job_id])
        next if job.nil?

        tag = Badges.job_tag(job)
        @ui.puts("             (waiting: #{tag} #{dialog_title(pending[:dialog])})")
      end
    end
  end
end
