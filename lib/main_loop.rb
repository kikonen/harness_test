# frozen_string_literal: true

require "io/console"
require_relative "input_path"
require_relative "worker"
require_relative "queued_event"
require_relative "ui/renderer"
require_relative "ui/spinner"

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

  def initialize(registry:, ui:, commands:, input_path:,
                 settings: nil, renderer: nil,
                 modeline: nil, logger: nil)
    @registry    = registry
    # The loop is the run's ONLY writer of console output, so the renderer it
    # paints with belongs here and not on a worker.
    @settings    = settings
    @injected_renderer = renderer
    @ui          = ui
    @commands    = commands
    @input_path  = input_path
    @modeline    = modeline
    @logger      = logger
    @spinner     = nil
    @draft       = nil
  end

  attr_reader :registry, :ui, :commands, :input_path, :modeline, :logger

  def shown_job
    registry.foreground_job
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

  def next_shown_event(timeout = Worker::DEFAULT_POLL_TIMEOUT)
    loop do
      event = registry.poll(timeout)
      return nil if event.nil?
      return event if shown_event?(event)

      registry.record(event)
      timeout = 0
    end
  end

  def run(trap_int: true)
    old_trap  = trap_int ? trap("INT") { raise Interrupt } : nil
    raw_stdin = hold_raw_stdin
    job       = nil     # the job whose :done ends the current drain (nil = idle)
    error     = []      # the drain's error slot (see #drain_tick)

    begin
      loop do
        if job.nil?
          text = read_prompt
          break if text.nil?
          break if commands.exiting? # a previous submit asked to leave

          # A submit that starts a turn (bare text, or a command that needs an
          # LLM round) posts its round on the worker. Live-ness is the JOB's
          # status and NOT handle's return value: an idle /compact or /retry
          # submits its own round and returns nothing, so reading the return
          # value sent the loop back to the prompt with the round running and
          # nobody draining it - the round rendered nothing, spinner included.
          commands.handle(text)
          job = shown_job if shown_job&.running?
          # A command that ENDS the run (/exit) is decided by its own effect,
          # not by a re-read: checking the flag before the dispatch made /exit
          # need a second submit to take effect.
          break if commands.exiting?

          ui.puts
          ui.puts "-" * 40
          ui.puts
          next
        end

        drain_tick(job, error)
        next unless drain_finished?(job)

        drain_remaining
        report_and_reset_turn(job, error[0])
        job    = nil
        error  = []
        ui.puts
        ui.puts "-" * 40
        ui.puts
      rescue Interrupt
        # Ctrl+C while a turn is live (or between ticks): a TURN abort.
        abort_turn(job)
        job   = nil
        error = []
      end
    rescue Interrupt
      # Ctrl+C AT the idle read: treat as a normal exit so history and the
      # session save.
      stop_all_workers
      raise
    ensure
      stop_all_workers
      clear_spinner
      trap("INT", old_trap) if trap_int
      raw_stdin&.cooked!
    end
  end

  def read_prompt
    loop do
      modeline&.call
      result = input_path.read(prefill: @draft)
      case result.status
      when :eof
        @draft = nil
        return nil
      when *InputPath::ROUND_TRIP
        @draft = result.text.to_s
        note = result.note
        ui.puts "  (#{note} - draft kept; press the submit key to send)" if note
        next
      end

      @draft = nil
      return result.text.to_s.gsub("\r\n", "\n")
    end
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

  def drain_finished?(job)
    return true if job.nil?

    worker = job.worker
    return true if worker.nil? || !worker.alive?

    queue = worker.event_queue
    return false unless queue.inbox_empty?
    return false if queue.pending_kinds.any? { |kind| kind != :note }

    !job.running?
  end

  def drain_tick(_job, error = [])
    catch(:turn_aborted) do
      poll_for_note

      msg = next_shown_event
      if msg.nil?
        show_spinner_if_waiting
        return
      end

      # The line is cleared for output that is about to be PRINTED, never for a
      # :spinner_detail: that event is the wait's live view, and clearing it here
      # meant a wait announced behind a rendered line (an auto-compact that
      # reports first, then summarises) erased its own spinner line and never got
      # another frame - the inbox only empties once that wait is over.
      clear_spinner if visible_spinner && msg[:type] != :spinner_detail
      while msg
        case msg[:type]
        when :done
          registry.record(msg)
        when :error_ctrl
          error[0] = msg[:content] if shown_event?(msg)
        when :__request__
          handle_request(msg)
        when :spinner_detail
          # Re-points the spinner (keeps it alive for the next tick).
        end

        store_and_render(msg) unless Worker::CONTROL_EVENTS.include?(msg[:type])
        msg = next_shown_event(0)
      end
    end
  end

  def abort_turn(job)
    job&.worker&.abort
    ui.puts "[interrupted]"
    logger&.info("Turn interrupted (job #{job&.id})") if logger
  end

  def report_and_reset_turn(job, error)
    drain_remaining
    commands.report_turn_error(job, error)
  end

  def hold_raw_stdin
    stdin = ui.stdin
    return nil unless self.class.raw_hold_host_supported? &&
      stdin.respond_to?(:raw) &&
      stdin.respond_to?(:tty?) && stdin.respond_to?(:input_pending?) && stdin.tty?

    stdin.raw!(intr: true)
    stdin
  rescue StandardError
    nil
  end

  def self.raw_hold_host_supported?
    !windows_console_host?
  end

  def self.windows_console_host?
    RbConfig::CONFIG.fetch("host_os", "").match?(/mswin|mingw|cygwin/)
  end

  def ensure_spinner_running
    return if visible_spinner

    detail  = shown_job.buffer.latest_head(:spinner_detail)&.content || {}
    spinner = UI::Spinner.new(
      detail[:message] || DEFAULT_SPINNER_MESSAGE,
      detail[:suffix],
      ui:)
    spinner.badge = -> { self.class.turn_badge(job: shown_job, harness: worker.harness) }
    spinner.elapsed = -> { worker.elapsed_label }
    spinner.start
    @spinner = spinner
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

  # The spinner's badge: the job that is working then the posture tags.
  def self.turn_badge(job:, harness: nil)
    tags = [job_tag(job), mode_badge(harness)].compact
    tags.empty? ? nil : tags.join(" ")
  end

  # Which job a turn belongs to. EVERY job is named, main included.
  def self.job_tag(job)
    return nil if job.nil?

    "[job #{job.id} #{job.kind}]"
  end

  def self.mode_badge(harness)
    tags = []
    tags << "[#{harness&.settings&.command_mode_label}]" if harness&.settings&.command_mode_label
    tags << "[#{harness&.settings&.stream_mode_label}]" if harness&.settings&.stream_mode_label
    tags << "[#{harness&.plan_mode_label}]" if harness&.plan_mode_label
    tags.empty? ? nil : tags.join(" ")
  end

  # The rule is the SHOWN JOB's state, not the queue's: a shown job whose worker
  # is in a round is working, so its spinner must be visible even while its own
  # queued work still fills a queue (issue #286: gating this on an empty inbox
  # left a submitted /compact or /retry with no spinner at all, because the
  # round's own work leaves the queue only when the wait is over). The registry
  # inbox is never consulted: a BACKGROUND job's events fill it constantly, which
  # would make an IDLE shown job's spinner flash on and off.
  def show_spinner_if_waiting
    return unless shown_job.running?

    ensure_spinner_running
    visible_spinner&.render!
  end

  def poll_for_note
    return unless worker&.harness

    return unless input_path.pending?

    clear_spinner
    commit_read(input_path.read(prefill: worker.note_draft, prompt: NOTE_PROMPT))
  end

  # A submitted block commits as one input event; EOF aborts the running turn.
  def commit_read(result)
    case result.status
    when :submitted
      worker.note_draft = nil
      text = result.text.to_s
      if text.strip.start_with?("/")
        commands.run_mid_turn(text)
        return
      end
      commit_input(registry.note_event(result.text))
    when *InputPath::ROUND_TRIP
      worker.note_draft = result.text
    when :eof
      # Like Ctrl+C: the worker must not keep working in the background.
      worker.abort
      throw(:turn_aborted)
    end
  end

  def commit_input(event)
    registry.route_input(shown_job.id, event)
    commit_note(event[:content])
  end

  # Main thread only.
  def commit_note(note)
    # The mailbox write belongs to the WORKER: routing the note delivered it to
    # the worker's EventQueue, whose :note dispatch sets the mailbox. Writing it
    # here too is a second writer of the same note (measured: the note landed
    # twice on a harness that counts its writes).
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
    # is answered into ITS inbox), never to the shown job's worker.
    target = registry.job(msg[:job])
    return unless target

    return target.respond(nil) unless msg[:kind] == :dialog

    dialog = msg[:dialog]
    if registry.denied?(target, dialog)
      target.respond(Job::DENIED_ANSWER)
      return
    end

    # Served on the MAIN thread (the loop owns stdin); the answer goes to the
    # job the request NAMED.
    target.respond(dialog.perform_direct(ui:))
  end

  def store_and_render(msg)
    type   = msg[:type]
    buffer = shown_job.buffer

    case type
    when :spinner_detail
      origin = msg[:origin] || :task
      buffer.put(type: :spinner_detail, origin:, content: msg[:content])
      payload = buffer.cell(origin, :spinner_detail).content
      payload = payload.is_a?(Hash) ? payload : { message: payload.to_s }
      ensure_spinner_running unless visible_spinner
      visible_spinner&.update_detail(**payload)
    when :text
      line = renderer.line(type:, content: msg[:content], origin: msg[:origin])
      ui.puts(line)
      buffer.put(type: :text, origin: msg[:origin] || :task, content: msg[:content])
      buffer.keep_window
    else
      line = renderer.line(type:, content: msg[:content], origin: msg[:origin])
      ui.puts(line) unless msg[:content].nil?
      buffer.put(type:, origin: msg[:origin] || :task, content: msg[:content])
      buffer.keep_window
    end
  end

  def drain_remaining
    loop do
      msg = next_shown_event(0)
      break unless msg
      next if msg[:type] == :done || msg[:type] == :error_ctrl

      store_and_render(msg)
    end
  end

  private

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
      markdown_max_width: @settings&.markdown_max_width)
  end
end
