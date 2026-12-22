# frozen_string_literal: true

require "io/console"
require "json"
require_relative "input_path"
require_relative "freeze_watchdog"
require_relative "error_text"
require_relative "worker"
require_relative "queued_event"
require_relative "ui/renderer"
require_relative "ui/dialog"
require_relative "ui/spinner"
require_relative "tools/dialog_tool"

# MainLoop: the run's ONE main loop on the MAIN thread (issue #286 increment 3).
# It replaces CLI#run's idle loop and the per-turn drain loop: the idle prompt
# read and a turn's event drain are two modes of the SAME loop. It owns stdin,
# the spinner and the ONE event queue. It holds NO worker: a worker belongs to
# its JOB, and the loop shows the FOREGROUND job, so it acts on shown_job.worker.
# A prompt submits a WORK item to that worker and drains its events; a submit
# while a turn is live is a note or a mid-turn command. There is no second reader of
# the queue and no second main. Design: doc/unified_loop_design.md, doc/worker_design.md.
class MainLoop
  NOTE_PROMPT = "> "
  IDLE_PROMPT = "  "
  DEFAULT_SPINNER_MESSAGE = "Working"
  # What the model is told about a call an interrupt never let run: a resumed
  # dialog's answer closes the batch it sat in, and those calls never happened
  # (#772).
  RESUMED_CALL_SKIPPED = "not run - the run was interrupted before this call ran"
  # The idle status line is the PROMPT line re-drawn as a live line: the glyph is
  # fixed (no animation) and there is no turn clock, because both describe a
  # round that is not running. The suffix is the run's own modeline.
  IDLE_SPINNER_GLYPH = "\u2022"
  # The dialog mode's glyph: the run waits on a HUMAN answer, so the line is a
  # fixed glyph like the idle frame's, not the working animation's.
  DIALOG_SPINNER_GLYPH = "\u25c9"
  # The run's save heartbeat: every interval the tick posts a :save ask onto
  # every LIVE job's queue, so a job whose own safe points are rare (a job
  # parked between turns, a sub-agent waiting) still persists at a steady
  # cadence. A finished job is not asked - its chain is static until it reopens.
  # The beat also refreshes the SYSTEM half (system.json, each job.json,
  # replay.json): main's alone to write, and no job can persist it for itself
  # (issue #725).
  SAVE_HEARTBEAT_INTERVAL = 60.0

  # How many of a sub-agent's recent buffer entries to replay when its dialog is
  # escalated to the user, so they can see WHY it asked before answering.
  CONTEXT_REPLAY = 8

  attr_reader :registry, :ui, :commands, :input_path, :logger

  def initialize(
    registry:, ui:,
    commands:,
    input_path:,
    system_saver:,
    settings: nil,
    renderer: nil,
    logger:
  )
    @registry    = registry
    # The loop is the run's ONLY writer of console output, so the renderer it
    # paints with belongs here and not on a worker.
    @settings    = settings
    @injected_renderer = renderer
    @ui          = ui
    @commands    = commands
    @input_path  = input_path
    @system_saver = system_saver
    @logger = logger

    # The loop wires the shared input path's routing to the LIVE registry and
    # the foreground target, so a mid-turn submit always reaches the shown
    # job's Job#deliver (the CLI leaves these unset; the loop owns them).
    wire_input_path_routing
    @spinner     = nil
    @draft       = nil
    @raw_stdin   = nil
    # The run's dialogs in ONE priority list (issue #778): the head is the
    # dialog being served - its header is on screen and its answer is collected
    # across ticks so other jobs keep draining (issue #639) - and the rest wait
    # behind it.
    @dialogs = []
    @next_save_beat = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SAVE_HEARTBEAT_INTERVAL
  end

  def shown_job
    registry.foreground_job
  end

  # A turn is busy when the shown job is live AND owns a worker. A job built by
  # the factory has its worker from the moment it gets a harness, but a job
  # restored from a save carries its SAVED status - so the status alone is not
  # enough to call it busy: with no worker nothing could ever end the turn.
  def turn_busy?
    job = shown_job
    !job.nil? && job.running? && !job.worker.nil?
  end

  def worker
    job = shown_job
    return nil if job.nil?

    # A job's worker runs for the job's whole life: the loop builds one the
    # first time it needs the job and never replaces it. An idle worker is a
    # live thread pending in its pop, so this returns it unchanged.
    job.worker || registry.worker_for(job)
  end

  def shown_event?(event)
    event[:job] == shown_job.id
  end

  def request_event(kind:, block:)
    worker.event_queue.post(QueuedEvent.build(kind:, job_id: shown_job.id, block:))
    self
  end

  def stop_all_workers
    registry.jobs.each { |job| job.worker&.stop }
  end

  # The registry inbox is ONE stream carrying every job's events. A tick takes
  # the next event whatever job it came from and records it: recording is where
  # a :done finishes ITS OWN job (JobRegistry#record), so a background job's
  # completion never depends on the foreground's state. Returns nil when the
  # inbox is empty (or the timeout passed).
  def next_event(timeout = Worker::DEFAULT_POLL_TIMEOUT)
    event = registry.poll(timeout)
    return nil if event.nil?

    registry.record(event)
    event
  end

  def run(trap_int: true)
    old_trap  = trap_int ? trap("INT") { raise Interrupt } : nil
    raw_stdin = hold_raw_stdin
    watchdog  = FreezeWatchdog.start_if_enabled
    error     = [] # the live turn's error slot (see #drain_tick)

    begin
      # The question a killed round never got an answer to goes back on screen
      # before the first tick, so a resume is not a dead job (#772).
      resume_pending_dialogs
      loop do
        eof = run_tick(error)
        # A command that ENDS the run (/exit) is decided by its own effect, not
        # by a re-read: checking the flag before the dispatch made /exit need a
        # second submit to take effect.
        break if eof || commands.exiting?
      end
    rescue Interrupt
      # Ctrl+C lands on the MAIN thread, which is only ever inside a tick here.
      # A BUSY worker gets a TURN abort and the loop keeps looping: the abort is
      # recorded on the turn's error slot so the next tick's drain reports it and
      # ends the turn. Re-raising here used to end the whole run - the turn was
      # aborted but the loop never saw it, so Ctrl+C during a live turn exited the
      # app. Only an interrupt with nothing busy is the quit gesture (like Ctrl-D)
      # and re-raises so history and the session save.
      if turn_busy?
        abort_turn(shown_job)
        error[0] = "interrupted (Ctrl+C)"
        retry
      end
      raise
    ensure
      stop_all_workers
      watchdog&.stop
      clear_spinner
      trap("INT", old_trap) if trap_int
      raw_stdin&.cooked!
    end
  end

  # ONE tick of the run: drain what is available, take input, draw the status
  # line. There is no idle branch and no drain branch - draining is what the tick
  # does while the shown job is live, and reading is what it does when the user
  # has typed. Returns true when stdin ended.
  def run_tick(error)
    # Processing the inbox is NOT gated on the foreground's liveness: a
    # background job that is not a dependency of the shown job posts to the same
    # stream, and gating its events on whether the user happens to be watching
    # that job left them undrained (issue #286). The tick always takes what is
    # there; foreground liveness decides only the status line and whether a
    # submit is a note or a prompt.
    # EXCEPT the tick that hands the line to a dialog (#dialog_read_requested?):
    # draining first would print the foreground's output BETWEEN the dialog's
    # header and the editor's prompt, and push the ask - the one thing the user
    # came to read - off the screen.
    ended = dialog_read_requested? ? false : drain_tick(shown_job, error)
    if ended
      report_finished_turn(shown_job, error[0])
      error.clear
    end
    repair_stale_turn_flag
    live = turn_busy?
    post_save_beat

    if active_dialog
      service_active_dialog
      live = turn_busy?
      render_status_line(live)
      return false
    end

    # The one input path: a live job takes the submit as a note or a mid-turn
    # command, an idle one as a prompt. On a host that holds stdin raw the idle
    # read is PEEK-GATED so the loop never blocks on stdin and a background
    # job's request is serviced between ticks; elsewhere it stays modal (see
    # #idle_read_peek_gated?).
    if live
      # A note read that hit Ctrl+D ends the TURN HERE (read_pending_note? aborts the
      # worker). The old throw(:turn_aborted) was caught by drain_tick's own
      # catch on the NEXT tick: the tick never saw the abort, the loop read the
      # swallowed EOF as "stdin ended", and Ctrl+D mid-turn exited the whole run.
      # The peek gate is trusted HERE even on a cooked tty: a whole line can sit
      # unread while the loop drains, and a Ctrl+D is exactly such a line - a
      # drain tick's read_pending_note? used to re-read that line on a busy worker and
      # hot-spun the loop instead of ending the turn.
      eof = read_pending_note?
      error[0] = "stdin closed (Ctrl+D)" if eof
    else
      eof = idle_read_eof?
    end

    report_finished_turn(shown_job, error[0]) if live && eof
    error.clear if live
    render_status_line(live)
    eof
  end

  # The save heartbeat. The main thread only POSTS - each job's own worker
  # performs the write on its own thread when it takes the :save event (an
  # idle worker takes it on its next tick, a live one at its next safe point).
  # Only a job with a HARNESS (a chain of its own) AND A LIVE WORKER (a reader
  # that will take the event) AND NOT ALREADY FINISHED is asked. A restored or
  # stopped job has no reader, so an ask to it would sit in its queue forever
  # and grow it. A FINISHED one-off is skipped too: it keeps a parked-but-alive
  # worker until the retention trim retires it, but its chain is static, so
  # re-saving it every beat is churn that never changes the file - the exit
  # save (SystemSaver#save_run) writes it whatever its status, and it reopens to
  # :running (resuming the beat) only when a new round claims it. The ask is
  # never gated on auto_save (the worker-side gates decide whether a write runs).
  def post_save_beat
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return if now < @next_save_beat

    @next_save_beat = now + SAVE_HEARTBEAT_INTERVAL
    registry.jobs.each do |job|
      next if job.finished? || job.harness.nil? || !job.worker&.alive?

      job.request_save
      logger.info("job #{job.id} save requested (heartbeat)")
    end
    write_system_half
  end

  # The beat's other half (issue #725): the system record - the jobs index, each
  # job's own record and its replay tail. A job's writer can only persist that
  # job's chain, so before this the system half existed only in the exit save (or
  # an explicit /save): a fatal crash lost every job started since the last one,
  # and the next run's prune then deleted those chain dirs. It is main's write and
  # it reads no chain, so it is safe beside live workers.
  def write_system_half
    # --no-auto-save (or 'auto_save: false') means no periodic writing, this
    # included; /save and the exit save stay the explicit ones.
    return if @settings && !@settings.auto_save_enabled?

    logger.info("system half saved (heartbeat)") if @system_saver.save_system_half
  rescue StandardError => e
    # A failed beat is not fatal to the run: the chain halves went out on their
    # own asks, and the next beat retries.
    logger.error ErrorText.detailed(e, "heartbeat system save failed")
  end

  # The drain saw the shown job's round end, but the job still claims
  # :running. A claim with no live worker round behind it is the stuck shape:
  # the loop would drain a turn nothing can ever end and the status line
  # would freeze at "N background job(s) working" (the e63caae8 report).
  # A repair never re-opens a finished job: reopen belongs to mark_running,
  # when a round actually starts on it; a claim with no round behind it goes
  # back to :pending. The claim itself stays honest for a worker still inside
  # its round - :done lands in #run_round's ensure, before @turn_live clears,
  # so a fresh round is never misread as stale.
  def repair_stale_turn_flag
    return unless shown_job&.running?

    worker = shown_job.worker
    return if worker&.turn_live?

    shown_job.restore_status(:pending) if shown_job.running?
  end

  # The idle half of the one input path. The prompt is the idle spinner's BASE:
  # the modeline line is drawn first, and the status frame is drawn over it, so
  # the run always shows the same line and typing simply replaces it with the
  # editor. Where the peek is trustworthy the tick only reads once a keypress is
  # seen, so a tick with nothing typed returns at once and the loop keeps
  # draining; elsewhere the read is modal. Answers whether stdin ended (the run's
  # quit gesture).
  def idle_read_eof?
    return false if idle_read_peek_gated? && !input_path.pending?

    # The status frame the loop has been drawing is the same line the editor now
    # takes over: erase it, then print the prompt line the user types into.
    clear_spinner
    ui.puts(modeline_text)
    idle_read_eof_result?(input_path.read(prefill: @draft))
  end

  # The peek only reports a lone keypress where stdin is held raw; on a cooked
  # tty nothing reaches it until a whole line has arrived (issue #473), and the
  # raw hold itself is refused on a Windows console because Ctrl+C must stay a
  # signal. A stdin that answers the peek at all (a test double, a pty) is gated
  # the same way, which is what the note path already relies on.
  def idle_read_peek_gated?
    input_path.stdin.respond_to?(:input_pending?) || raw_stdin_held?
  end

  # An idle submit is dispatched by the command handler: bare text submits a
  # turn, a "/command" runs inline, "!cmd" runs a shell command. Live-ness is
  # read back from the JOB, never from handle's return value - an idle /compact
  # or /retry submits its own round and returns nothing, and keying the drain on
  # the return value sent the loop back to the prompt with the round running and
  # nobody draining it. Answers whether the submit was an EOF.
  def idle_read_eof_result?(result)
    case result.status
    when :eof
      @draft = nil
      return true
    when *InputPath::ROUND_TRIP
      @draft = result.text.to_s
      note = result.note
      # The parenthetical aside is renderer prose: the indent and the wrap
      # belong to the :note role, not to this emitter (#469 follow-up).
      if note
        ui.puts(
          renderer.line(
            type: :note,
            content: "(#{note} - draft kept; press the submit key to send)"))
      end
      return false
    end

    @draft = nil
    commands.handle(result.text.to_s.gsub("\r\n", "\n"))
    false
  end

  # -- Drain state ------------------------------------------------------------
  # The drain is a STATE of the run loop, not a nested loop or a modal helper:
  # each iteration of #run renders one tick of the live turn. A command that
  # needs its own LLM round (an idle /compact, /retry) submits the WORK item
  # and returns the job it belongs to (#submit_turn); the SAME loop then drains
  # it. There is no re-entrant turn mode and nothing blocks the main thread, so
  # a submit while a turn is live can only be a note or a request event.

  def begin_turn(event, &block)
    if block
      event = QueuedEvent.build(
        kind: event.kind,
        job_id: event.job_id,
        payload: event.payload,
        block:)
    end
    worker.event_queue.post(event)
    # Live-ness is marked HERE, on the JOB, the moment the round is posted - the
    # loop reads it back to decide to drain, and a worker that has not admitted
    # the round yet cannot race that read.
    shown_job.mark_running
    shown_job
  end

  # The end of a shown job's turn is not inferred from queue contents: it is the
  # :done event the worker pushes when the processing of a round ends. A drain
  # tick answers whether it read one for the SHOWN job - a background job's
  # :done finishes its own job in the registry and ends nothing here.
  def drain_tick(_job, error = [])
    ended = false
    catch(:turn_aborted) do
      msg = next_event
      if msg.nil?
        show_spinner_if_waiting
        return ended
      end

      # The status line gives up its row at the PRINT (#print_line), never here:
      # an erase keyed to the batch's FIRST event left the frame in place for every
      # later event of the batch, which is the routine shape under streaming - a
      # wait re-points itself on every chunk, so a batch opens with a
      # :spinner_detail and the tool's status line printed behind the frame.
      while msg
        mine = shown_event?(msg)
        case msg[:type]
        when :done
          ended = true if mine
        when :error_ctrl
          error[0] = msg[:content] if mine
        when :__request__
          # A request is answered on THIS thread and its answer prints, so the
          # status line must give up its row first.
          erase_status_line
          handle_request(msg)
        when :spinner_detail
          # Re-points the spinner (keeps it alive for the next tick).
        end

        # The registry stored it in its own job's buffer; only the SHOWN job's
        # event is rendered on the console.
        render_event(msg) if mine && !Worker::CONTROL_EVENTS.include?(msg[:type])
        msg = next_event(0)
      end
    end
    ended
  end

  def abort_turn(job)
    worker = job&.worker
    worker&.abort
    drop_head if active_dialog&.dig(:job_id) == job&.id
    # A round that does not observe StopSignal within the abort grace (work
    # blocked in a C call the interpreter cannot interrupt) is STILL live, so the
    # loop would read the user's next submit as a steering note into a turn they
    # already abandoned and the prompt is silently lost. Force-stop such a worker
    # so the job reads idle and the next submit runs as a fresh turn
    # (MainLoop#worker rebuilds it). (issue #604)
    job.stop_worker if worker&.turn_live?
    print_line(renderer.line(type: :ack, content: "interrupted"))
    logger.info("Turn interrupted (job #{job&.id})")
  end

  # The turn's end, whoever saw it end: drain what the round still owes, hand
  # the error to the commands object, and print the separator the renderer owns
  # (issue #286 formatter sweep - a client cannot be expected to know a pattern
  # baked into the loop).
  def report_finished_turn(job, error_value)
    # The turn's output takes the row the spinner last drew.
    erase_status_line
    drain_remaining
    commands.report_turn_error(job, error_value)
    ui.puts
    ui.puts(renderer.line(type: :rule))
    ui.puts
  end

  def hold_raw_stdin
    stdin = ui.stdin
    return nil unless self.class.raw_hold_host_supported? &&
      stdin.respond_to?(:raw) &&
      stdin.respond_to?(:tty?) && stdin.respond_to?(:input_pending?) && stdin.tty?

    stdin.raw!(intr: true)
    # Recorded so the idle read knows its peek is real (#idle_read_peek_gated?).
    @raw_stdin = stdin
    stdin
  rescue StandardError
    nil
  end

  def raw_stdin_held?
    !@raw_stdin.nil?
  end

  def self.raw_hold_host_supported?
    !windows_console_host?
  end

  def self.windows_console_host?
    RbConfig::CONFIG.fetch("host_os", "").match?(/mswin|mingw|cygwin/)
  end

  # The idle prompt line (moved out of CLI, issue #286): a bracketed model name
  # (effort inside it) then the posture tags, then the context indicator on the
  # SAME line. The posture tags come from the SAME builder the spinner badge uses,
  # so consent and streaming cannot read differently in the two places. The line
  # is RETURNED, never printed: the loop draws it as its status line and prints it
  # only when the editor takes the line over. The job tag is on it whether or not
  # the job has a harness yet - it names WHICH job the next prompt goes to.
  def modeline_text
    harness = shown_job&.harness
    tags = [self.class.job_tag(shown_job, peers: active_agent_count)].compact

    if harness
      manager = harness.session_manager
      profile = manager&.active_profile_name
      effort  = manager&.param_overrides&.reasoning_effort_display
      tags.unshift("[#{profile ? "#{profile} (#{effort})" : effort}]")
      badge   = self.class.mode_badge(harness)
      tags   << badge if badge
      retry_tag = self.class.retry_badge(shown_job)
      tags     << retry_tag if retry_tag
    end

    prefix = "#{tags.join(' ')} > "
    ctx = harness&.context_indicator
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
    detail  = shown_job.buffer.latest_head(:spinner_detail)&.content || {}
    spinner = UI::Spinner.new(
      detail[:message] || DEFAULT_SPINNER_MESSAGE,
      detail[:suffix],
      ui:)
    spinner.badge = lambda do
      self.class.turn_badge(
        job: shown_job,
        harness: worker.harness,
        peers: active_agent_count)
    end
    spinner.elapsed = -> { worker.elapsed_label }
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

    visible_spinner.glyph = IDLE_SPINNER_GLYPH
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
    busy = registry.jobs.count { |job| job != shown_job && job.running? }
    busy.positive? ? "#{busy} background job(s) working" : ""
  end

  # The dialog frame: the ask's title, the SHOWN job's tag (the status line's
  # job tag names the shown job in EVERY frame - the asking job is named on the
  # dialog head and by /dialog) and a count of the dialogs held behind it. The
  # dialog is a MODE of the loop like the turn and idle frames.
  def ensure_dialog_spinner_running
    ensure_spinner_running
    return unless visible_spinner

    visible_spinner.glyph = DIALOG_SPINNER_GLYPH
    visible_spinner.bare  = true
    visible_spinner.elapsed = nil
    visible_spinner.badge = dialog_spinner_badge
    # The dialog is already on screen - this frame NAMES it - so the marker would
    # only repeat what the user is looking at. What waits BEHIND it stays on the
    # badge, which is the count this frame owns.
    visible_spinner.alert = nil
    visible_spinner.update_detail(
      message: dialog_spinner_message,
      suffix: self.class.job_tag(shown_job, peers: active_agent_count))
  end

  def dialog_spinner_message
    title = dialog_title(active_dialog[:dialog])
    title.empty? ? "dialog" : "dialog: #{title}"
  end

  def dialog_spinner_badge
    # The head is on screen; the badge counts what waits BEHIND it (#778).
    count = @dialogs.size - 1
    count.positive? ? "[#{count} dialog(s) waiting]" : nil
  end

  # How many OTHER live agents the run has (issue #680): every registry job
  # that is not the shown one and not finished - working peers, idle open
  # conversable peers, live /jobs additions. The badge shows this as +N next
  # to the shown job's id; a finished one-off researcher stops counting.
  def active_agent_count
    shown = shown_job
    registry.jobs.count { |job| job != shown && !job.finished? }
  end

  # Dialogs a PERSON has to answer (issue #753): every job blocked on a dialog
  # request, less the one being served right now - that one is on screen as the
  # dialog frame. Keyed on the dialog KIND, not on #awaiting?: a request no
  # human is part of must not raise the marker.
  def outstanding_dialog_count
    served = active_dialog ? 1 : 0

    [registry.jobs.count(&:awaiting_dialog?) - served, 0].max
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
    palette = UI::Renderer.palette_for(ui:, settings: @settings)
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

  # One console line of the loop's own output. It always owns a row of its own,
  # so a status line still on screen gives that row up FIRST. The erase belongs
  # to the print, not to the drain tick: a tick-level erase keyed to the batch's
  # first event let everything later in that batch print behind the frame.
  def print_line(line)
    erase_status_line
    ui.puts(line)
  end

  # Erase the status line and leave the spinner running: its next frame redraws
  # the line once the output is through, so the animation does not restart.
  def erase_status_line
    visible_spinner&.clear_line
  end

  # The spinner's badge: the job that is working then the posture tags.
  def self.turn_badge(job:, harness: nil, peers: 0)
    tags = [job_tag(job, peers:), mode_badge(harness)].compact
    tags.empty? ? nil : tags.join(" ")
  end

  # Which job a turn belongs to. EVERY job is named, main included. +N
  # (issue #680) marks how many OTHER live agents the run has, read live so
  # a peer starting or finishing reaches the next frame.
  def self.job_tag(job, peers: 0)
    return nil if job.nil?

    marker = peers.positive? ? " +#{peers}" : ""
    "[job #{job.id} #{job.kind}#{marker}]"
  end

  def self.mode_badge(harness)
    tags = []
    tags << "[#{harness&.settings&.command_mode_label}]" if harness&.settings&.command_mode_label
    tags << "[#{harness&.settings&.stream_mode_label}]" if harness&.settings&.stream_mode_label
    tags << "[#{harness&.plan_mode_label}]" if harness&.plan_mode_label
    tags.empty? ? nil : tags.join(" ")
  end

  # A shown job left mid-turn - a round that failed (a lost LLM connection), an
  # interrupted turn, or a resumed job saved as interrupted - is replayable with
  # /retry. Flag it on the idle line so the user sees the retry is possible
  # instead of having to try /retry blindly (issue #671). It asks the JOB, which
  # is the one predicate /retry itself gates on (Job#retryable?): a finished or
  # mid-round job shows no hint, because the command refuses those (#751).
  def self.retry_badge(job)
    job&.retryable? ? "[retry?]" : nil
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
    return unless shown_job.running? && !shown_job.worker.nil?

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
    if active_dialog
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

  # The live half of the one input path: one pending note read, committed here.
  # Answers whether the read ENDED the live turn (Ctrl+D on an empty buffer):
  # a live read never quits the run - it aborts the TURN, like Ctrl+C, and the
  # tick that gets true reports the turn and keeps looping. The old
  # throw(:turn_aborted) was caught by drain_tick's own catch on the NEXT tick,
  # where the loop read the swallowed EOF as "stdin ended" and the run exited.
  def read_pending_note?
    return false unless worker&.harness

    return false unless input_path.pending?

    clear_spinner
    result = input_path.read(prefill: shown_job.note_draft, prompt: NOTE_PROMPT)
    case result.status
    when :submitted
      shown_job.note_draft = nil
      text = result.text.to_s
      # One dispatcher for both read paths (#661): the shared #dispatch owns
      # what a "!cmd" and a "/command" mean while a turn is live (the bang
      # runs on the main thread, the worker on its own; a safe slash command
      # runs inline) and consumes the line. Only a bare line falls through:
      # it is not routed here but committed, so the live worker takes it as a
      # steering note.
      commit_input(text) if commands.dispatch(text, live: true) == :text
    when *InputPath::ROUND_TRIP
      shown_job.note_draft = result.text
    when :eof
      # Like Ctrl+C: the worker must not keep working in the background.
      abort_turn(shown_job)
      return true
    end
    false
  end

  def commit_input(text)
    # Route through the run's ONE input path (the CLI wires it with the live
    # registry + foreground target): the submit reaches the foreground job's
    # queue whatever the path's static wiring looks like.
    input_path.route(text)
    commit_note(text)
  end

  # Main thread only.
  def commit_note(note)
    # The loop only ACKS the line it read. Applying the submit - running a turn
    # or holding it for the live turn - is the worker's decision, so the loop
    # never writes the note anywhere itself.
    line = renderer.line(
      type: :ack_note,
      content: note,
      origin: "note",
      ack: "got it")
    ui.puts(line)
    shown_job.buffer.put(type: :note, origin: :user_note, content: note)
  end

  def handle_request(msg)
    # The answer routes to the job the request NAMED (a background job's request
    # is served on THIS thread), never to the shown job's worker by default.
    target = registry.job(msg[:job])
    return unless target

    return answer_request(target, nil) unless msg[:kind] == :dialog

    dialog = msg[:dialog]
    # Name the asking job on the dialog head. With the parent's own dialog and a
    # sub-agent's both on screen they share the "[dialog]" head otherwise, and the
    # user cannot tell which editor they are typing into (issue #633).
    dialog.source = "job #{target.id} #{target.kind}" if dialog.respond_to?(:source=)

    # ONE dialog is ever on screen, and that is the whole rule (owner): the shown
    # job's own ask and a background job's take the input path the same way, and
    # whatever arrives while one is open is HELD behind it. A live turn is NOT a
    # reason to hold - a background job's ui.dialog is a request for a HUMAN to
    # confirm, and holding it behind a turn is what left a sub-agent parked with
    # nothing on the status line while its parent looked perfectly normal
    # (#753's field report).
    if active_dialog
      hold_dialog(target, dialog)
    else
      start_dialog(target.id, dialog)
    end
  end

  # Queue a dialog BEHIND the one being served AND SAY SO. The queue is loop
  # state the user cannot see, and a held ask that surfaces later - the moment
  # the dialog in front of it closes - reads as a different dialog entirely.
  def hold_dialog(job, dialog)
    @dialogs << dialog_entry(job.id, dialog)
    print_line(
      renderer.line(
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

  # Put the queue's head on screen: what the asking job was doing - unless it is
  # the SHOWN job, whose own work the user is already reading - then the ask's
  # header. EVERY change of head goes through here (a new ask, an answered one,
  # a rotated one, an interrupted one), so the ONE dialog on screen is always
  # the head and there is no state where asks wait with nothing presented (#778).
  def present_head
    state = active_dialog
    return if state.nil?

    job = registry.job(state[:job_id])
    erase_status_line
    render_sub_agent_context(job) if context_replay_wanted?(state, job)
    state[:dialog].render_header(ui)
  end

  # What the asking job was doing, printed when the user is not already watching
  # it. A RESUMED ask is exempt: its job redrew its own output when the run came
  # back, so replaying the tail a second time would print the same block twice
  # (#772).
  def context_replay_wanted?(state, job)
    state[:resumed].nil? && !job.nil? && !registry.foreground?(job.id)
  end

  # Take the dialog being served off the screen and hand it to the next ask
  # waiting behind it.
  def drop_head
    @dialogs.shift
    present_head
  end

  # The queue's ONE entry shape (issue #778): who asked and what it asked, plus
  # the bits of state a SERVED dialog carries - the editor's draft, the request
  # for the next tick to read it, and (for an ask a RESUME rebuilt from the saved
  # chain) what its answer has to be written back into. Every entry has all of
  # them, which is what lets a dialog rotated off the head keep its draft.
  def dialog_entry(job_id, dialog, resumed: nil)
    { job_id:, dialog:, draft: nil, read_now: false, resumed: }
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
    job = registry.job(state[:job_id])
    # The worker is alive but no longer awaiting: the request was answered from
    # elsewhere (abort/stop sent INTERRUPTED_ANSWER). The active dialog is stale.
    if job.nil? || (job.worker&.alive? && !job.awaiting?)
      drop_head
      return
    end

    clear_spinner
    result = input_path.read(prefill: state[:draft], prompt: UI::Editor::DIALOG_PROMPT)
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
      return if commands.dispatch(result.text.to_s, live: turn_busy?) != :text

      done, value = state[:dialog].resolve_choice(result, ui)
      if done
        finish_dialog(state[:job_id], value)
      else
        state[:draft] = value
      end
    end
  end

  # The peek gate for the active dialog: on hosts where stdin can be peeked
  # (raw mode), wait for a keypress before entering the editor read. Elsewhere
  # (tests, Windows) read immediately - same as the idle read on those hosts.
  # An explicit /dialog BYPASSES the gate (#request_dialog_read): waiting for a
  # keypress is what left the user typing at a spinner while their console
  # scrolled, and the ask they came to answer sat behind it.
  def dialog_input_ready?
    return true if dialog_read_requested?

    !idle_read_peek_gated? || input_path.pending?
  end

  # A dialog resolved: route the answer to the job that asked, then take it off
  # the screen and present the ask waiting behind it.
  def finish_dialog(job_id, value)
    target = registry.job(job_id)
    state = @dialogs.find { |entry| entry[:job_id] == job_id }
    if state && state[:resumed]
      answer_resumed_dialog(state, target, value)
    else
      answer_request(target, value) if target
    end
    drop_head
  end

  # Write a resumed ask's answer into the chain that asked: the call the user
  # answered takes it, the batch's other open calls are closed, and the job's
  # round is posted again so the model carries on with the answer in hand (#772).
  def answer_resumed_dialog(state, job, value)
    session = job&.harness&.session
    return if session.nil?

    session.close_unanswered_calls(
      call_id: state[:resumed][:call_id],
      answer: Tools::DialogTool.format_choice(value),
      skipped: RESUMED_CALL_SKIPPED)
    post_resumed_retry(job)
  end

  # The routing /retry itself uses: the shown job's round rides the loop, another
  # job's rides its own worker's queue.
  def post_resumed_retry(job)
    return if job.nil? || job.harness.nil?

    block = -> { job.harness.session_manager.retry }
    if job.equal?(shown_job)
      commands.submit_turn(kind: :retry, job_id: job.id, block:)
    else
      job.worker || registry.worker_for(job)
      job.event_queue.post(QueuedEvent.build(kind: :retry, job_id: job.id, block:))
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

    clear_spinner
    state[:dialog].render_header(ui)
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

  # The dialogs waiting BEHIND the one being served, each named by the job that
  # asked AND by what it asked: a bare job tag does not tell the user whether
  # they can answer it.
  def list_waiting_dialogs
    @dialogs.drop(1).each do |pending|
      job = registry.job(pending[:job_id])
      next if job.nil?

      tag = self.class.job_tag(job)
      ui.puts("             (waiting: #{tag} #{dialog_title(pending[:dialog])})")
    end
  end

  # A dialog's title trimmed to its first line - the same trim the dialog frame
  # uses, so the frame and the list name an ask the same way.
  def dialog_title(dialog)
    dialog.title.to_s.split("\n").first.to_s.strip
  end

  # Serve a background job's dialog (blocking path for callers that need it):
  # replay what it was doing, then ask the user and route the answer back.
  def escalate_background_dialog(job, dialog)
    job = registry.job(job) if job.is_a?(Integer)
    return if job.nil? || job.finished?

    erase_status_line
    render_sub_agent_context(job)
    answer_request(job, dialog.perform_direct(ui:))
  end

  # The ask is only answerable if the user can see why the sub-agent asked: a
  # compact replay of its own recent work (its buffer), never the foreground's.
  def render_sub_agent_context(job)
    header = renderer.line(
      type: :note,
      origin: "sub-agent",
      content: "job ##{job.id} (#{job.kind}) needs your input - recent work:")
    ui.puts(header)
    job.buffer.tail(CONTEXT_REPLAY).each do |entry|
      next if entry.content.nil? || entry.content.to_s.strip.empty?

      line = renderer.line(
        type: entry.type,
        origin: entry.origin,
        content: entry.content.to_s)
      ui.puts(line)
    end
  end

  # A request is answered on the CHANNEL the requester waits on: a live worker
  # blocks in its own reply queue, so its worker answers that; a job with no live
  # worker is answered into its inbox.
  def answer_request(job, value)
    worker = job.worker
    worker&.alive? ? worker.respond(value) : job.respond(value)
  end

  # Storing and rendering are DIFFERENT acts with different owners. Storing is
  # the registry's: JobRegistry#record already put the event into the buffer of
  # the job the event NAMED, so a background job's events are stored in its own
  # buffer and the loop must not store them again - let alone into the
  # foreground's. What is the loop's alone is RENDERING: the console and the
  # spinner show the SHOWN job only.
  def render_event(msg)
    type = msg[:type]

    case type
    when :spinner_detail
      # The spinner reads the HEAD the registry stored for the shown job.
      cell = shown_job.buffer.cell(msg[:origin] || :task, :spinner_detail)
      payload = cell&.content
      payload = payload.is_a?(Hash) ? payload : { message: payload.to_s }
      ensure_spinner_running unless visible_spinner
      visible_spinner&.update_detail(**payload)
    when :text
      print_line(renderer.line(type:, content: msg[:content], origin: msg[:origin]))
    else
      line = renderer.line(type:, content: msg[:content], origin: msg[:origin])
      # An entry the posture renders to nothing prints nothing (issue #784: a capped
      # reasoning entry at 0), so the test is on the rendered line, not the payload.
      print_line(line) unless line.empty?
    end
  end

  def drain_remaining
    loop do
      msg = next_event(0)
      break unless msg
      next unless shown_event?(msg)
      next if msg[:type] == :done || msg[:type] == :error_ctrl

      render_event(msg)
    end
  end

  private

  # The one input path is shared by the idle read and a note read; the loop
  # gives it its LIVE routing so commit_input's route reaches the foreground
  # job whatever the path's static wiring looks like.
  def wire_input_path_routing
    input_path.registry = -> { registry }
    input_path.target   = -> { shown_job }
  end

  # Resolved PER RENDER, not once per run: the palette is the SINK's live reader,
  # so a mid-session /palette switch reaches the loop's own lines - the same
  # reason Reporting#main_thread_renderer rebuilds. A Renderer needs a resolved
  # UI::Palette, not the callable. The markdown posture is read live too, so a
  # mid-session /markdown switch reaches the next answer.
  def renderer
    return @injected_renderer if @injected_renderer

    UI::Renderer.new(
      palette: UI::Renderer.palette_for(ui:, settings: @settings),
      ui:,
      markdown: @settings&.markdown?,
      markdown_max_width: @settings&.markdown_max_width,
      reasoning_lines: @settings&.reasoning_lines)
  end

  # Queue the asks a RESUME rebuilt from the saved chains (#772): a job whose
  # chain still ends on a ui.dialog call that was never answered. They join the
  # ONE dialog queue like any ask - the head is the one being served - but their
  # answer has no worker to be replied to, so #finish_dialog writes it into the
  # chain instead.
  def queue_resumed_asks(asks)
    asks.each do |ask|
      @dialogs << dialog_entry(ask[:job].id, ask[:dialog], resumed: ask)
    end
    present_head
  end

  # A resumed run puts the question it never got back on screen: the ui.dialog
  # call a saved chain is still waiting on carries its arguments, and they are
  # the only durable copy of it. Scanning the registry needs no "was this a
  # resume" flag - a fresh run's chains hold no such call.
  def resume_pending_dialogs
    asks = registry.jobs.filter_map { |job| resume_ask_for(job) }
    queue_resumed_asks(asks) unless asks.empty?
  end

  # The ask ONE job's chain is still waiting on, nil when there is none or when
  # the call cannot be rebuilt into a question.
  def resume_ask_for(job)
    call = job.harness&.session&.unanswered_dialog_ask
    return nil if call.nil?

    dialog = dialog_tool.build_dialog(call_args(call))
    return nil if dialog.is_a?(String)

    { job:, dialog:, call_id: call[:id] }
  end

  def dialog_tool
    @dialog_tool ||= Tools::DialogTool.new(logger:)
  end

  # A call's arguments are JSON text in the chain; the builder takes the hash the
  # model sent. Unparseable means there is no question to rebuild.
  def call_args(call)
    JSON.parse(call.dig(:function, :arguments).to_s)
  rescue JSON::ParserError
    {}
  end
end
