# frozen_string_literal: true

require "fileutils"

require "reline"

require_relative "harness_error"
require_relative "cli_options"
require_relative "harness"
require_relative "file_list"
require_relative "error_text"
require_relative "job_registry"
require_relative "system_saver"
require_relative "history_manager"
require_relative "session_locator"
require_relative "command_handler"
require_relative "main_loop"
require_relative "ui"
require_relative "harness_factory"
require_relative "session_logger"
require_relative "startup_banner"

# -- CLI ------------------------------------------------------------------

class CLI
  attr_reader :settings,
    :registry,
    :file_list,
    :locator,
    :commands,
    :system_saver,
    :harness_factory,
    :history,
    :ui,
    :saved_jobs

  attr_reader :logger

  def initialize(options = nil, ui = nil)
    options ||= CLIOptions.parse
    @settings = SystemSettings.from_options(options)

    @resume         = options[:resume]
    @continue       = options[:continue]
    @list_sessions  = options[:list_sessions]
    @delete_session = options[:delete_session]

    @ui = ui || UI::Console.new(
      stdout: $stdout, stdin: $stdin,
      palette: -> { @settings.output_palette })

    @locator = SessionLocator.new(@settings.workdir)

    # A terminal --list-sessions / --delete-session run needs only where sessions
    # live (the working directory, a settings value): it builds no logger and no
    # FileList, so it neither mints a run id nor leaves a stray log behind.
    return if terminal_mode?

    # Identity first (#276): resolve the id, build the logger, and only THEN the
    # FileList - so the FileList is always handed a real logger. Building it here
    # before the logger existed left it nil, and every access grant/revoke logged
    # through nil and raised (issue #623).
    @locator.session_id = @locator.resolve_id(
      resume: @resume,
      newest: !!@continue)
    @logger = SessionLogger.build(@locator.session_log_path)
    @file_list = build_file_list
  end

  def foreground_harness
    @registry&.foreground_job&.harness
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
      settings: @settings,
      logger:)

    @system_saver = SystemSaver.new(@locator, @registry, logger:)

    @harness_factory = HarnessFactory.new(
      registry: @registry,
      locator: @locator,
      settings: @settings,
      file_list: @file_list,
      system_saver: @system_saver,
      logger:)

    @registry.job_factory = @harness_factory

    saved_fg = resume_data ? resume_data[:foreground_job] : nil
    if resume_data
      restore_jobs(resume_data, saved_fg)
    else
      @harness_factory.add_harness_job(kind: :main, base_file_list: @file_list)
    end

    @history  = HistoryManager.new(@file_list.workdir, session_id: @locator.session_id)
    foreground_harness.history = @history

    @commands = CommandHandler.new(
      registry: @registry,
      file_list: @file_list,
      ui: @ui,
      settings: @settings,
      system_saver: @system_saver,
      harness_factory:,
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

    setup

    @history.load

    UI::Editor.submit_on_enter = !!@settings.double_enter_submit
    UI::Editor.external_editor = @settings.editor

    startup_banner.print

    begin
      input_path = InputPath.new(ui: @ui, prompt: MainLoop::IDLE_PROMPT)
      input_path.target   = -> { @registry.foreground_job }
      input_path.registry = -> { @registry }

      @commands.main_loop = MainLoop.new(
        registry: @registry, ui: @ui, commands: @commands,
        input_path:,
        settings: @settings,
        logger:)

      @main_loop = @commands.main_loop
      @main_loop.run
    rescue Interrupt
      # Ctrl+C at the prompt: treat as a normal exit so history and the session save.
      logger.info "prompt read interrupted (Ctrl+C)"
      # The bracketed line is the :ack role: the bracket shape and the indent
      # are pattern the renderer owns, not this emitter (#469).
      ui.puts
      ui.puts(renderer.line(type: :ack, content: "interrupted"))
    end

    # An MCP server is a subprocess this run spawned; closing them stops a server
    # outliving the CLI.
    foreground_harness.close_mcp

    settings_only_change = @history.has_pending_entries?
    @history.save

    id = auto_save_session(settings_only_change)
    ui.puts "Goodbye."
    if id
      ui.puts "Session saved as #{id} (#{@locator.relative_path(@locator.system_file_path)})."
      ui.puts "Resume it later with: #{resume_cli_string(id)}"
    end
    0
  end

  private

  # A --list-sessions / --delete-session run acts on saved sessions and exits: it
  # needs only where sessions live (the locator), so #initialize returns before
  # building a logger or FileList - no run id is minted, no stray log written.
  def terminal_mode?
    @list_sessions || !@delete_session.to_s.strip.empty?
  end

  def startup_banner
    StartupBanner.new(
      ui: @ui, settings: @settings,
      harness: foreground_harness, registry: @registry, resumed: resumed_run?,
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
    !!@continue || !@resume.to_s.strip.empty?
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
      job       = @harness_factory.add_harness_job(
        kind: restore[:kind].to_sym,
        resume_data: resume,
        launch: restore[:launch],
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
      @harness_factory.add_harness_job(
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
