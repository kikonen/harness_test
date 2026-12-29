# frozen_string_literal: true

require "fileutils"

require "reline"

require_relative "turn_engine_error"
require_relative "cli_options"
require_relative "turn_engine"
require_relative "acp/agent"
require_relative "acp/bridge"
require_relative "acp/connection"
require_relative "file_list"
require_relative "error_text"
require_relative "job_registry"
require_relative "system_saver"
require_relative "history_manager"
require_relative "session_locator"
require_relative "command_handler"
require_relative "main_loop"
require_relative "ui"
require_relative "turn_engine_factory"
require_relative "session_logger"
require_relative "startup_banner"

# -- CLI ------------------------------------------------------------------

class CLI
  # Exit status meaning "relaunch me into the current code" (issue #695).
  # 75 is the BSD EX_TEMPFAIL slot - a "retry the whole invocation" code no
  # ordinary run path produces; the bin/harness launcher loops on exactly it.
  EXIT_RELAUNCH = 75

  attr_reader :settings,
    :registry,
    :file_list,
    :locator,
    :commands,
    :system_saver,
    :turn_engine_factory,
    :history,
    :ui,
    :saved_jobs

  attr_reader :logger

  def initialize(options = nil, ui = nil)
    options ||= CLIOptions.parse
    @settings = SystemSettings.from_options(options)

    @resume         = options[:resume]
    @relaunch_handoff = options[:relaunch_file]
    @list_sessions  = options[:list_sessions]
    @delete_session = options[:delete_session]
    @acp            = options[:acp]
    @ui             = ui

    @locator = SessionLocator.new(@settings.workdir)

    # A terminal --list-sessions / --delete-session run needs only where sessions
    # live (the working directory, a settings value): it builds no logger and no
    # FileList, so it neither mints a run id nor leaves a stray log behind.
    # It serves no wire either - #run returns from process_args before run_acp -
    # so its console writes to stdout like any terminal's.
    if terminal_mode?
      @ui ||= build_console($stdout)
      return
    end

    # Identity first (#276): resolve the id, build the logger, and only THEN the
    # FileList - so the FileList is always handed a real logger. Building it here
    # before the logger existed left it nil, and every access grant/revoke logged
    # through nil and raised (issue #623).
    @locator.session_id = @locator.resolve_id(resume: @resume)
    @logger = SessionLogger.build(@locator.session_log_path)
    @file_list = build_file_list

    # Under ACP stdout IS the protocol's wire (#827), and stderr belongs to the
    # client, which may discard it: a terminal line this run prints goes into the
    # SESSION LOG instead, where the run's other events already are and where the
    # startup line says to look. The logger exists by now, so the sink writes
    # through it. Input is untouched - UI::Console reads its own stdin.
    @ui ||= build_console(@acp ? UI::LogSink.new(@logger) : $stdout)
  end

  def foreground_turn_engine
    # Terminal mode builds no registry: `&.` guards ONE call, not the chain.
    @registry&.foreground_job&.turn_engine
  end

  def process_args
    return 0 if list_sessions
    return 0 if delete_session

    nil
  end

  def setup
    return self if @setup_done

    @setup_done = true

    resume_data = resumed_run? ? @locator.read_session : nil
    # The saved tag comes back with the session record (#670), so the banner,
    # /about and /session show it and a re-save keeps it.
    @locator.tag = resume_data[:tag] if resume_data

    @registry = JobRegistry.new(
      next_id: resume_data ? resume_data[:next_id].to_i : 0,
      max_memory: @settings.output_tail_memory || OutputBuffer::DEFAULT_MAX_MEMORY,
      max_spawn_depth: @settings.max_spawn_depth || JobRegistry::DEFAULT_MAX_SPAWN_DEPTH,
      max_saved: @settings.resume_replay_entries,
      tasks_kept: @settings.output_tasks_kept,
      logger:)

    @system_saver = SystemSaver.new(@locator, @registry, settings: @settings, logger:)

    @turn_engine_factory = TurnEngineFactory.new(
      registry: @registry,
      locator: @locator,
      settings: @settings,
      file_list: @file_list,
      system_saver: @system_saver,
      logger:)

    @registry.job_factory = @turn_engine_factory

    saved_fg = resume_data ? resume_data[:foreground_job] : nil
    if resume_data
      restore_jobs(resume_data, saved_fg)
    else
      @turn_engine_factory.add_turn_engine_job(kind: :main, base_file_list: @file_list)
    end

    # Report the saved session's MCP tools against this run's own, once, from
    # the run's one shared manager (#687). No key: nothing to compare.
    if resume_data
      @turn_engine_factory.mcp_manager.report_saved_session(resume_data[:mcp_connected])
    end

    @history  = HistoryManager.new(
      @locator.workdir, session_id: @locator.session_id, logger:)
    foreground_turn_engine.history = @history

    @commands = CommandHandler.new(
      registry: @registry,
      file_list: @file_list,
      ui: @ui,
      settings: @settings,
      system_saver: @system_saver,
      turn_engine_factory:,
      locator: @locator,
      logger:)

    self
  end

  def list_sessions
    return unless @list_sessions

    Commands::SessionsCommand.new(
      locator: @locator, ui: @ui).handle("")

    true
  end

  def delete_session
    id = @delete_session.to_s.strip
    return if id.empty?

    id = @locator.find_id!(id)
    session_dir = File.join(@locator.sessions_dir, id)
    FileUtils.remove_entry(session_dir)
    ui.puts "Deleted session #{id} (#{session_dir})."

    true
  end

  def run
    status = process_args
    return status if status

    # The relaunch handshake (issue #695): the launcher hands this run the path
    # of its per-invocation handoff file ON ARGV (#727), never the environment.
    # Everything this run later spawns - MCP servers, every shell.run child, a
    # nested harness started through bin/harness (this very repo does that) -
    # inherits ENV, and a nested run must never write into the outer launcher's
    # handoff file nor read this run's restart note. An env handoff could not
    # keep that promise: a spawn wrapped in Bundler.with_unbundled_env restores
    # the boot ENV for the child, so the deletion was undone at the boundary.
    read_relaunch_handoff

    setup

    @history.load

    # ACP mode (issue #756): stdout is the protocol's wire from here on.
    return run_acp if @acp

    UI::Editor.submit_on_enter = !!@settings.double_enter_submit
    UI::Editor.external_editor = @settings.editor

    startup_banner.print

    begin
      input_path = InputPath.new(ui: @ui, prompt: MainLoop::IDLE_PROMPT, logger:)
      input_path.target   = -> { @registry.foreground_job }
      input_path.registry = -> { @registry }

      @commands.main_loop = MainLoop.new(
        registry: @registry, ui: @ui, commands: @commands,
        input_path:,
        system_saver: @system_saver,
        settings: @settings,
        logger:)

      @main_loop = @commands.main_loop
      post_relaunch_prompt
      @main_loop.run
    rescue Interrupt
      # Ctrl+C at the prompt: treat as a normal exit so history and the session save.
      logger.info "prompt read interrupted (Ctrl+C)"
      # The bracketed line is the :ack role: the bracket shape and the indent
      # are pattern the renderer owns, not this emitter (#469).
      ui.puts
      ui.puts(renderer.line(type: :ack, content: "interrupted"))
    end

    # An MCP server is a subprocess this run spawned; closing the run's ONE
    # manager (#687) stops it outliving the CLI.
    @turn_engine_factory.close_mcp

    settings_only_change = @history.has_pending_entries?
    @history.save

    id = auto_save_session(settings_only_change)
    ui.puts "Goodbye."
    if id
      ui.puts "Session saved as #{id} (#{@locator.relative_path(@locator.system_file_path)})."
      ui.puts "Resume it later with: #{resume_cli_string(id)}"
    end
    # The relaunch handshake (issue #695): the harness.restart tool set the
    # flag, exiting? ended the run like /exit did, and the save above is
    # done. EXIT_RELAUNCH tells the bin/harness launcher to re-enter the
    # SAME session on the reloaded code; any other status - system errors
    # included - exits as before.
    if @settings.relaunch_requested?
      handoff_relaunch_id(id)
      return CLI::EXIT_RELAUNCH
    end
    0
  end

  # What the launcher's PREVIOUS run left in the handoff file: line 1 the
  # session id (a log fact; the re-entry gets it through --resume anyway),
  # line 2 the reason, line 3+ the model's note, which may be multi-line. An
  # empty or missing file is the FIRST run of the invocation: no reason and no
  # restart prompt.
  def read_relaunch_handoff
    @relaunch_reason = nil
    @relaunch_note   = nil
    path = @relaunch_handoff.to_s
    return if path.empty?

    content = File.read(path)
    # Consume on read: a run that exits 75 WITHOUT saving would otherwise leave
    # the previous run's id in the file, and the launcher - whose no-id abort is
    # the only break in the loop - would keep relaunching into that id forever.
    File.truncate(path, 0)

    return if content.strip.empty?

    lines = content.split("\n", -1)
    @relaunch_reason = lines[1].to_s.strip
    @relaunch_note   = Array(lines[2..]).join("\n").strip
  rescue SystemCallError => e
    logger.warn "relaunch handoff read failed: #{e.message}"
  end

  # The relaunch handoff (issue #695): the re-entry must resume THIS session,
  # not whichever save is newest - several harnesses on one repo make 'latest'
  # a race, not a fact. The launcher passes a per-invocation file path; the id
  # written here pins the re-entry to exactly this session. Same file the run
  # READ at startup, and the reason/note go back to the restarted run the same
  # way: three lines, no rejection of empties, so the reader's lines are the
  # writer's lines whatever the note is.
  def handoff_relaunch_id(id)
    path = @relaunch_handoff
    return if path.nil? || path.empty?

    if id.nil?
      logger.warn "relaunch requested but the session did not save; the " \
                  "launcher cannot pin the resume"
      return
    end
    reason = @settings.relaunch_reason.to_s
    note   = @settings.relaunch_note.to_s
    begin
      # Line 1: the session id the launcher resumes; line 2: why the run
      # ended; line 3+: the model's note for the restarted run.
      File.write(path, [id, reason, note].join("\n"))
    rescue SystemCallError => e
      logger.warn "relaunch handoff write failed: #{e.message}"
    end
  end

  # The restart prompt (issue #695): the launcher re-entered this session
  # after a relaunch and names the reason through the handoff file's second
  # line. A resumed run cannot otherwise tell a relaunch
  # from a plain resume - the model would keep assuming the pre-restart code
  # is under it, which is the whole thing the restart was for. Posted like an
  # idle submit (record + submit_turn), so the run loop drains it as its
  # first turn.
  def post_relaunch_prompt
    reason = @relaunch_reason.to_s.strip
    return if reason.empty?

    cli_report(
      :note,
      "(restarted run - the previous turns ran on the " \
        "pre-restart code; relaunching into updated code)",
      origin: "restart")
    note = @relaunch_note.to_s.strip
    briefing = note.empty? ? "" : " Instructions left by the process that " \
                                  "restarted you - follow them: #{note}"
    commands.handle(
      "RESTART NOTE: this session was just restarted (reason: #{reason}) " \
        "and is now running on the updated code - everything above this line " \
        "was produced by the PREVIOUS process, whose code and tools may " \
        "differ. Continue where the session left off, re-verifying anything " \
        "that assumed the old state (re-run tests, re-read files you " \
        "patched).#{briefing}")
  end

  private

  # The ACP run (issue #756): the connection loop IS the run loop - no banner,
  # no prompt, no goodbye, nothing else on stdout. The session saves on the way
  # out like any other run, and that save is best-effort: a failure is logged,
  # never raised over the run's own error (the ensure below).
  def run_acp
    connection = nil
    bridge = Acp::Bridge.new(
      registry:, turn_engine_factory:, file_list:, logger:,
      # The bridge asks the CLIENT for a consent the console would have shown;
      # the connection is built just below, so this closes over the local.
      request: ->(method, params) { connection.request(method, params) })
    agent = Acp::Agent.new(
      bridge:,
      logger:,
      notify: ->(method, params) { connection.notify(method, params) })
    connection = Acp::Connection.new(
      input: $stdin, output: $stdout, agent:, logger:)
    # The log's own path on the line: a client-spawned agent's state dir follows
    # the client's project dir, not the checkout the code lives in.
    logger.info "acp: serving on stdio (pid #{Process.pid}, " \
      "log #{@locator.session_log_path})"
    connection.run
    0
  rescue Interrupt
    logger.info "acp: input closed (interrupt)"
    0
  ensure
    acp_close_mcp
    acp_save_session
  end

  # The ACP way out, ONE step per concern: an exception thrown inside an
  # `ensure` REPLACES the one already leaving #run_acp, so a step that raises
  # would swallow the run's real error (an Interrupt still propagates, as it
  # does everywhere). Each step is guarded on its own, so one failure cannot
  # cost the session its save. The log is the record of what did not happen:
  # under ACP $stdout IS the wire, so nothing here may print.
  def acp_close_mcp
    @turn_engine_factory.close_mcp
  rescue StandardError => e
    logger.error ErrorText.detailed(e, "acp mcp close failed")
  end

  def acp_save_session
    settings_only_change = acp_history_pending?
    @history.save
    auto_save_session(settings_only_change)
  rescue StandardError => e
    logger.error ErrorText.detailed(e, "acp session save failed")
  end

  # The one read in the save path that is not already best-effort:
  # HistoryManager#save and CLI#auto_save_session each rescue internally, but
  # this compares the Reline buffer against the history file through a bare
  # File.foreach. An unreadable file degrades the FLAG, not the save.
  def acp_history_pending?
    @history.has_pending_entries?
  rescue StandardError => e
    logger.error ErrorText.detailed(e, "acp history read failed")
    false
  end

  # A --list-sessions / --delete-session run acts on saved sessions and exits: it
  # needs only where sessions live (the locator), so #initialize returns before
  # building a logger or FileList - no run id is minted, no stray log written.
  def terminal_mode?
    @list_sessions || !@delete_session.to_s.strip.empty?
  end

  # The run's console. `stream` is what its lines land on: $stdout for a
  # terminal, the session log under ACP (#827). Under ACP $stdin IS the wire,
  # so the console gets NO stdin there and #gets reads nothing (#836).
  def build_console(stream)
    UI::Console.new(
      stdout: stream, stdin: @acp ? nil : $stdin,
      palette: -> { @settings.output_palette })
  end

  def startup_banner
    StartupBanner.new(
      ui: @ui, settings: @settings,
      turn_engine: foreground_turn_engine, registry: @registry, resumed: resumed_run?,
      locator: @locator)
  end

  def build_file_list
    file_list = FileList.new(
      [],
      workdir: @settings.workdir,
      protected_dirs: @settings.protected_dirs,
      logger:)
    seed_standing_grant(file_list)
    file_list
  end

  def seed_standing_grant(file_list)
    return unless @settings.grant_workdir?

    workdir = file_list.workdir
    return if file_list.sensitive?(workdir)

    file_list.add_dir(workdir, :rw)
    file_list.add_dir(workdir, :d)
  end

  def resume_cli_string(id)
    ref = @locator.tag || id
    parts = ["bin/harness", "--resume #{ref}"]
    parts << "-d #{@locator.workdir}" unless @locator.workdir == Dir.pwd
    parts.join(" ")
  end

  def resumed_run?
    !@resume.to_s.strip.empty?
  end

  def report_dropped_jobs
    dropped = @system_saver.dropped_job_ids
    return if dropped.empty?

    logger.info "dropped job ids: #{dropped.join(', ')}"

    # Parenthetical aside as renderer prose: the indent belongs to the :note
    # role, not to this emitter (#469 follow-up).
    ui.puts(
      renderer.line(
        type: :note,
        content: "(jobs #{dropped.join(', ')} were dropped from this session - " \
                 "their output is not resumed)"))
  end

  def restore_jobs(resume_data, saved_fg)
    @saved_jobs = Array(resume_data[:jobs])
    saved_edges = []
    @system_saver.job_restores.each do |restore|
      main_turn = restore[:id].zero?
      resume    = main_turn ? resume_data.merge(restore[:session]) : restore[:session]
      job       = @turn_engine_factory.add_turn_engine_job(
        kind: restore[:kind].to_sym,
        resume_data: resume,
        launch: restore[:launch],
        type: restore[:type],
        mission: restore[:mission],
        base_file_list: main_turn ? @file_list : nil,
        id: restore[:id])
      job.restore_status(restore[:status])

      @registry.restore_replay_tail(restore[:replay_tail], job: job.id)
      # The requester edge is a Job reference, but jobs are rebuilt in id order
      # and a child may come before the parent it names, so the link is deferred
      # to a second pass once every saved job exists (issue #286: an open peer's
      # parent link must survive a resume, or agent.list orphaned it).
      saved_edges << [job, restore[:requested_by]] unless restore[:requested_by].nil?
    end

    saved_edges.each do |job, requester_id|
      job.link_requester(@registry.job(requester_id))
    end

    if @registry.jobs.empty?
      @turn_engine_factory.add_turn_engine_job(
        kind: :main, resume_data:, base_file_list: @file_list)
      @registry.restore_replay_tail(resume_data[:replay_tail])
      return report_dropped_jobs
    end

    @registry.foreground = saved_fg if @registry.job(saved_fg)
    @registry.restore_replay_tail(@system_saver.replay_tail_of(@registry.foreground))

    logger.info "jobs restored: #{@registry.jobs.map(&:id).join(', ')} " \
      "(foreground ##{@registry.foreground})"

    report_dropped_jobs
  end

  def auto_save_session(settings_only_change = false)
    return nil unless @registry.any_job_has_session_state? || settings_only_change

    @system_saver.save_run
  rescue StandardError => e
    logger.error ErrorText.detailed(e, "auto-save failed")
    cli_report(:warn, "could not auto-save session: #{e.message}", origin: "session")
    nil
  end

  def cli_report(role, message, origin:)
    ui.puts(renderer.line(type: role, content: { message: }, origin:))
  end

  # Resolved PER RENDER, so a mid-session /palette switch reaches the CLI's
  # own report lines - the same rule as MainLoop#renderer.
  def renderer
    UI::Renderer.new(
      palette: UI::Renderer.palette_for(ui:, settings: @settings), ui:)
  end
end
