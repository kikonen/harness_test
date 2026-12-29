# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'job_registry'
require 'system_settings'
require 'commands/about_command'

# /about (issue #607, split by #786): the run's GLOBAL facts - one field/value
# table plus a "Tips:" bullet list. The session's own facts (id, tag, log file)
# belong to /session, so this spec also pins their ABSENCE here.
RSpec.describe Commands::AboutCommand do
  # An engine double light enough for /about: it answers the read-only facts the
  # command prints and nothing else.
  def turn_engine(vision: false, mcp_notes: [], profile: 'm', target: 'openai', base: 'http://x')
    Object.new.tap do |h|
      manager = Object.new
      manager.define_singleton_method(:active_profile_name) { profile }
      manager.define_singleton_method(:target_display) { target }
      h.define_singleton_method(:session_manager) { manager }
      h.define_singleton_method(:model_config) { Object.new.tap { |c| c.define_singleton_method(:base_url) { base } } }
      h.define_singleton_method(:vision?) { vision }
      h.define_singleton_method(:mcp_status_notes) { mcp_notes }
    end
  end

  # A locator double: /about reads the working directory off it - and NOTHING
  # else. A locator that answers only #workdir is the proof no session fact is
  # read here (#786): session_id or tag would raise NoMethodError.
  def stub_locator(workdir: Dir.pwd)
    Object.new.tap do |l|
      l.define_singleton_method(:workdir) { workdir }
    end
  end

  def run(settings:, turn_engine:, locator: stub_locator)
    io = StringIO.new
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, turn_engine:)
    described_class.new(
      registry:, file_list: FileList.new([], workdir: locator.workdir,
                                              logger: Logger.new(File::NULL)),
      settings:, locator:, ui: UI::Console.new(stdout: io)
    ).handle('')
    # The palette paints the cells and a long cell wraps inside its column, so
    # a phrase can split across lines WITH color runs between the pieces; strip
    # the colors and collapse the whitespace, then assert on content only.
    io.string.gsub(/\e\[[0-9;]*m/, '').gsub(/\s+/, ' ')
  end

  it 'prints the model with its endpoint and base url' do
    out = run(settings: SystemSettings.from_options({}), turn_engine: turn_engine)

    expect(out).to include('Model')
    expect(out).to include('m (openai @ http://x)')
  end

  # issue #786: the session's own facts live in /session. The locator double
  # answers ONLY #workdir, so a read of the session id or the tag would raise -
  # and the rendered output names neither.
  it 'shows no session fact: the id, tag and log file are /session\'s' do
    out = run(settings: SystemSettings.from_options({}), turn_engine: turn_engine)

    expect(out).not_to include('Session id')
    expect(out).not_to include('Tag')
    expect(out).not_to include('Log file')
  end

  it 'names the working directory as a table row' do
    out = run(settings: SystemSettings.from_options({}), turn_engine: turn_engine,
              locator: stub_locator(workdir: 'C:/work/project'))

    expect(out).to include('Working directory')
    expect(out).to include('C:/work/project')
  end

  # issue #527: the pid is a run fact (/about owns it since #786), and the kill
  # hint is only useful beside the number.
  it 'shows the process id with the kill hint' do
    out = run(settings: SystemSettings.from_options({}), turn_engine: turn_engine)
    hint = Gem.win_platform? ? "taskkill /PID #{Process.pid} /T /F" : "kill #{Process.pid}"

    expect(out).to include('Process id')
    expect(out).to include("#{Process.pid} (#{hint})")
  end

  it 'names the standing file grant and what still asks' do
    out = run(settings: SystemSettings.from_options({}), turn_engine: turn_engine)

    expect(out).to include('File consent')
    expect(out).to include('standing grant on')
    expect(out).to include('read, write and delete inside')
  end

  it 'names per-path consent when grant_workdir is off' do
    out = run(settings: SystemSettings.from_options(grant_workdir: false), turn_engine: turn_engine)

    expect(out).to include('per-path consent - every file and directory asks')
  end

  # The command consent posture moved from the banner to /about (issue #607).
  it 'names the MANUAL posture when nothing is armed' do
    out = run(settings: SystemSettings.from_options(command_safety_check: true), turn_engine: turn_engine)

    expect(out).to include('Command consent')
    expect(out).to include('MANUAL - unapproved commands ask')
  end

  it 'names YOLO with the disaster floor still asking' do
    out = run(settings: SystemSettings.from_options(yolo: true), turn_engine: turn_engine)

    expect(out).to include('YOLO - unapproved commands run without asking')
    expect(out).to include('disaster commands still ask')
  end

  it 'appends the denylist relaxation only when that floor is relaxed' do
    out = run(settings: SystemSettings.from_options(command_safety_denylist_safe_approve: true),
              turn_engine: turn_engine)

    expect(out).to include('MANUAL')
    expect(out).to include('denylist + "safe:" also runs')
    expect(out).to include('command_safety_auto_approve: denylist')
  end

  it 'names the palette and the streaming posture' do
    out = run(settings: SystemSettings.from_options({}), turn_engine: turn_engine)

    expect(out).to include('Output palette')
    expect(out).to include('LLM responses')
    expect(out).to include('buffered')
  end

  it 'reports the streamed posture when streaming is on' do
    out = run(settings: SystemSettings.from_options(stream: true), turn_engine: turn_engine)

    expect(out).to include('LLM responses')
    expect(out).to include('streamed')
  end

  # The image posture is gated on a declared server: MCP servers are the only
  # source of tool-result images, and the two cases behave differently.
  it 'names the image posture only when servers are declared' do
    plain = run(settings: SystemSettings.from_options({}), turn_engine: turn_engine)
    expect(plain).not_to include('Tool-result images')

    files = run(
      settings: SystemSettings.from_options(mcp_servers: [{ name: 'fs', command: 'ruby', args: [], env: {} }]),
      turn_engine: turn_engine)
    expect(files).to include('files only (no vision profile)')

    inlined = run(
      settings: SystemSettings.from_options(mcp_servers: [{ name: 'fs', command: 'ruby', args: [], env: {} }]),
      turn_engine: turn_engine(vision: true))
    expect(inlined).to include('inlined to the model')
  end

  it 'lists each MCP status note as its own row' do
    out = run(
      settings: SystemSettings.from_options({}),
      turn_engine: turn_engine(mcp_notes: ["MCP server 'fs' failed to start (boom)"]))

    expect(out).to include('MCP')
    expect(out).to include("MCP server 'fs' failed to start (boom)")
  end

  # The tips the banner used to print: a "Tips:" header and bullet points, the
  # header naming the block so no bullet repeats "Tip:".
  it 'shows the input tips as a header and bullet points' do
    out = run(settings: SystemSettings.from_options({}), turn_engine: turn_engine)

    expect(out).to include('Tips:')
    expect(out).to include('- type a plain message (no /)')
    expect(out).to include('runs a shell command locally')
    expect(out).to include('steer it mid-turn')
    expect(out).not_to include('Tip: ')
  end
end
