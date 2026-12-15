# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'job_registry'
require 'system_settings'
require 'commands/about_command'

# /about (issue #607): the run facts the startup banner no longer prints. The
# banner is a one-liner; the model / image posture / consent / palette /
# streaming / MCP / tips bulk lives here so it is reachable mid-session.
RSpec.describe Commands::AboutCommand do
  # A harness double light enough for /about: it answers the read-only facts the
  # command prints and nothing else.
  def harness(vision: false, mcp_notes: [], profile: 'm', target: 'openai', base: 'http://x')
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

  # A locator double: /about reads the session id and tag off it, so the default
  # run supplies one (the command dereferences it without a safe-nav now). It also
  # answers #workdir, which /about now reads off the locator (#627).
  def stub_locator(session_id:, tag: nil, workdir: Dir.pwd)
    Object.new.tap do |l|
      l.define_singleton_method(:session_id) { session_id }
      l.define_singleton_method(:tag) { tag }
      l.define_singleton_method(:workdir) { workdir }
    end
  end

  def run(settings:, harness:, workdir: Dir.pwd,
          locator: stub_locator(session_id: 'sess-default', tag: 'tag-default',
                                workdir: Dir.pwd))
    io = StringIO.new
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, harness:)
    described_class.new(
      registry:, file_list: FileList.new([], workdir:, logger: Logger.new(File::NULL)),
      settings:, locator:, ui: UI::Console.new(stdout: io)
    ).handle('')
    # The compact facts render as a field/value table and the long prose lines are
    # word-wrapped, so a phrase can split across a line; assert on content, not
    # layout.
    io.string.gsub(/\s+/, ' ')
  end

  it 'prints the model with its endpoint and base url' do
    out = run(settings: SystemSettings.from_options({}), harness: harness)

    expect(out).to include('Model')
    expect(out).to include('m (openai @ http://x)')
  end

  # The session id lives on the run's locator (the session carries none); /about
  # must print it, as the startup banner always did.
  it 'shows the session id from the run locator' do
    locator = stub_locator(session_id: 'sess-9be7')
    out = run(settings: SystemSettings.from_options({}), harness: harness, locator:)

    expect(out).to include('Session id')
    expect(out).to include('sess-9be7')
  end

  # issue #670: the tag names the session beside its id, when one is set.
  it 'shows the session tag from the run locator' do
    locator = stub_locator(session_id: 'sess-9be7', tag: 'auth-refactor')
    out = run(settings: SystemSettings.from_options({}), harness: harness, locator:)

    expect(out).to include('Tag')
    expect(out).to include('auth-refactor')
  end

  it 'omits the session id row when the run has no session id' do
    locator = stub_locator(session_id: nil)
    out = run(settings: SystemSettings.from_options({}), harness: harness, locator:)

    expect(out).not_to include('Session id')
  end

  it 'names the standing file grant and what still asks' do
    out = run(settings: SystemSettings.from_options({}), harness: harness)

    expect(out).to include('File consent: standing grant on')
    expect(out).to include('read, write and delete inside')
  end

  it 'names per-path consent when grant_workdir is off' do
    out = run(settings: SystemSettings.from_options(grant_workdir: false), harness: harness)

    expect(out).to include('File consent: per-path consent - every file and directory asks')
  end

  # The command consent posture moved from the banner to /about (issue #607).
  it 'names the MANUAL posture when nothing is armed' do
    out = run(settings: SystemSettings.from_options(command_safety_check: true), harness: harness)

    expect(out).to include('Command consent: MANUAL - unapproved commands ask')
  end

  it 'names YOLO with the disaster floor still asking' do
    out = run(settings: SystemSettings.from_options(yolo: true), harness: harness)

    expect(out).to include('Command consent: YOLO - unapproved commands run without asking; ' \
                           'disaster commands still ask')
  end

  it 'appends the denylist relaxation only when that floor is relaxed' do
    out = run(settings: SystemSettings.from_options(command_safety_denylist_safe_approve: true), harness: harness)

    expect(out).to include('Command consent: MANUAL')
    expect(out).to include('denylist + "safe:" also runs')
    expect(out).to include('command_safety_auto_approve: denylist')
  end

  it 'names the palette and the streaming posture' do
    out = run(settings: SystemSettings.from_options({}), harness: harness)

    expect(out).to include('Output palette')
    expect(out).to include('LLM responses')
    expect(out).to include('buffered')
  end

  it 'reports the streamed posture when streaming is on' do
    out = run(settings: SystemSettings.from_options(stream: true), harness: harness)

    expect(out).to include('LLM responses')
    expect(out).to include('streamed')
  end

  # The image posture is gated on a declared server: MCP servers are the only
  # source of tool-result images, and the two cases behave differently.
  it 'names the image posture only when servers are declared' do
    plain = run(settings: SystemSettings.from_options({}), harness: harness)
    expect(plain).not_to include('Tool-result images')

    files = run(
      settings: SystemSettings.from_options(mcp_servers: [{ name: 'fs', command: 'ruby', args: [], env: {} }]),
      harness: harness)
    expect(files).to include('files only (no vision profile)')

    inlined = run(
      settings: SystemSettings.from_options(mcp_servers: [{ name: 'fs', command: 'ruby', args: [], env: {} }]),
      harness: harness(vision: true))
    expect(inlined).to include('inlined to the model')
  end

  it 'lists each MCP status note' do
    out = run(
      settings: SystemSettings.from_options({}),
      harness: harness(mcp_notes: ["MCP server 'fs' failed to start (boom)"]))

    expect(out).to include("MCP: MCP server 'fs' failed to start (boom)")
  end

  it 'carries the input tips the banner used to print' do
    out = run(settings: SystemSettings.from_options({}), harness: harness)

    expect(out).to include('type a plain message (no /)')
    expect(out).to include('runs a shell command locally')
    expect(out).to include('steer it mid-turn')
  end
end
