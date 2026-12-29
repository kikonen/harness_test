# frozen_string_literal: true

require_relative "session_locator"
require_relative "ui"

# -- StartupBanner --------------------------------------------------------
# The startup facts a run prints before its prompt loop. It reads the run's own
# state and writes only through the injected UI; the resumed tail is drawn
# BEFORE the banner so the facts stay one block. Rationale: doc/startup_banner_design.md
class StartupBanner
  def initialize(ui:, settings:, turn_engine:, registry:, resumed:, locator:)
    @locator  = locator
    @ui       = ui
    @settings = settings
    @turn_engine = turn_engine
    @registry = registry
    @resumed  = resumed
  end

  # The previous exchange first, then the banner: the replay used to sit in the
  # middle of the facts, forcing a scroll to find them. resume.replay_on_startup
  # (default on) gates the automatic redraw; /replay still shows it when off.
  def print
    print_resume_replay if @resumed && @settings.resume_replay_on_startup?
    print_banner
  end

  private

  # The session's name at a glance: "tag (id)" once a tag is set (#670), the bare
  # id otherwise. The id is always shown so the log path and a future --resume
  # stay unambiguous.
  def session_display
    tag = @locator.tag
    tag.nil? ? @locator.session_id : "#{tag} (#{@locator.session_id})"
  end

  def print_banner
    # The banner is a glanceable one-liner (issue #607); the bulk of the run facts
    # moved to /about. What stays here is the identity a user needs at a glance and
    # the failures that must be said out loud (a repaired harness.md, MCP problems).
    @ui.puts "TurnEngine ready. Type /help, /about, /exit."

    # Show the session id so the user knows where its log is written and which id a
    # later /save or --resume refers to.
    @ui.puts "Session: #{session_display} (log: #{session_log_path_display})"

    # The pid is here because the case it serves is a run that must be killed from
    # outside - a hung run no longer responds to its own prompt loop. /about
    # repeats it (with the kill hint) when the banner has already scrolled away.
    @ui.puts "Process: #{Process.pid}"

    # A rules file that is not valid UTF-8 now LOADS (bad bytes replaced) instead of
    # crashing, so the repair must be said out loud: the prompt the model got is not
    # byte-for-byte what harness.md holds.
    if @turn_engine.rules_repair_note
      @ui.puts "  [harness.md repaired: #{@turn_engine.rules_repair_note}]"
    end

    # MCP servers the user declared. Each connected server and each problem is reported
    # here, so the run never silently pretends its MCP tools are available.
    @turn_engine.mcp_status_notes.each do |note|
      @ui.puts "  [mcp] #{note}"
    end

    @ui.puts
  end

  # Redraw the saved OutputBuffer tail of the previous run. The buffer records what was
  # SHOWN, so replaying it through UI::Renderer restores how the last topic looked, not
  # just the raw conversation. An empty tail prints nothing.
  def print_resume_replay
    tail = @registry.foreground_buffer.replay_tail
    return if tail.empty?

    renderer = UI::Renderer.new(
      palette: @settings.output_palette,
      markdown: @settings.markdown?,
      markdown_max_width: @settings.markdown_max_width,
      reasoning_lines: @settings.reasoning_lines)
    # A block-width rule on each side keeps the previous exchange a distinct block,
    # separate from the run facts that follow it.
    rule = "-" * UI::Renderer::RULE_WIDTH
    @ui.puts
    @ui.puts rule
    @ui.puts "Resumed output (the last exchange of the previous session):"
    tail.each do |entry|
      line = renderer.line(
        type: entry.type,
        content: entry.content,
        origin: entry.origin)
      @ui.puts line unless line.empty? # a posture may render an entry to nothing (#784)
    end
    @ui.puts rule
    @ui.puts
  end

  # The log path relative to the workdir (an absolute path would duplicate the
  # Working directory line above).
  def session_log_path_display
    @locator.relative_path(@locator.session_log_path)
  end
end
