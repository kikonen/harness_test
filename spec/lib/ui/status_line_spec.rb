# frozen_string_literal: true

require 'logger'
require 'ui/console'
require 'ui/status_line'
require 'job_registry'
require 'system_settings'
require 'stringio'

# The owner seam of UI::StatusLine: MainLoop's DYNAMIC state, re-read live per
# frame. The stub answers exactly what the loop answers - the shown job, its
# worker, the dialog queue - so a frame that reads past the seam fails here
# instead of reaching into a real loop.
class StatusLineOwnerStub
  attr_accessor :shown_job, :worker, :active_dialog, :dialogs

  def initialize(shown_job:, worker:)
    @shown_job     = shown_job
    @worker        = worker
    @active_dialog = nil
    @dialogs       = []
  end

  # The loop's own trim, mirrored: a dialog's title, first line, stripped.
  def dialog_title(dialog)
    dialog.title.to_s.split("\n").first.to_s.strip
  end
end

# The shown job's worker stand-in: the two reads the turn frame makes of it.
class StatusLineWorkerStub
  attr_accessor :turn_engine

  def elapsed_label
    '3s'
  end
end

RSpec.describe UI::StatusLine do
  let(:logger) { Logger.new(File::NULL) }
  let(:settings) do
    SystemSettings.from_options({ auto_save: true, output_palette: 'none' })
  end
  let(:ui) { UI::Console.new(stdout: StringIO.new, stdin: StringIO.new) }

  # An engine stand-in with the reads the modeline and the badges make.
  def turn_engine_stub(profile: nil, effort: nil, consent: nil, stream: nil,
                   plan: nil, retry_pending: false, context: nil)
    overrides = Object.new
    overrides.define_singleton_method(:reasoning_effort_display) { effort }
    manager = Object.new
    manager.define_singleton_method(:owner_job=) { |_job| nil }
    manager.define_singleton_method(:active_profile_name) { profile }
    manager.define_singleton_method(:param_overrides) { overrides }
    session = Object.new
    session.define_singleton_method(:pending?) { retry_pending }
    posture = Object.new
    posture.define_singleton_method(:command_mode_label) { consent }
    posture.define_singleton_method(:stream_mode_label) { stream }
    h = Object.new
    h.define_singleton_method(:session_manager) { manager }
    h.define_singleton_method(:session) { session }
    h.define_singleton_method(:settings) { posture }
    h.define_singleton_method(:plan_mode_label) { plan }
    h.define_singleton_method(:context_indicator) { context }
    h
  end

  def dialog_stub(title)
    d = Object.new
    d.define_singleton_method(:title) { title }
    d
  end

  # A line over a REAL registry: real jobs, real buffers, real awaiting state.
  def build(turn_engine: nil)
    registry = JobRegistry.new(logger:)
    shown = registry.add_job(kind: :main)
    shown.attach_turn_engine(turn_engine) if turn_engine
    owner = StatusLineOwnerStub.new(shown_job: shown,
                                    worker: StatusLineWorkerStub.new)
    line = UI::StatusLine.new(owner:, ui:, settings:, registry:)
    [line, owner, registry, shown]
  end

  it 'composes the modeline from profile, effort, tags and context' do
    turn_engine = turn_engine_stub(profile: 'opus', effort: 'high', consent: 'YOLO',
                           context: 'ctx 42%')
    line, = build(turn_engine:)

    expect(line.modeline_text)
      .to eq('ctx 42% [opus (high)] [job 0 main] [YOLO] > ')
  end

  it 'the modeline names the shown job even with no turn_engine' do
    line, = build

    expect(line.modeline_text).to eq('[job 0 main] > ')
  end

  it 'the modeline carries the stream, plan and retry tags' do
    turn_engine = turn_engine_stub(profile: 'opus', effort: 'high', stream: 'STREAM',
                           plan: 'PLAN', retry_pending: true)
    line, = build(turn_engine:)

    expect(line.modeline_text)
      .to eq('[opus (high)] [job 0 main] [STREAM] [PLAN] [retry?] > ')
  end

  it 'the turn frame carries the job badge and a live clock' do
    line, = build
    line.ensure_spinner_running

    expect(line.visible_spinner.badge.call).to eq('[job 0 main]')
    expect(line.visible_spinner.elapsed.call).to eq('3s')
  end

  it 're-reads the owner live: peers and the shown job are not snapshots' do
    line, owner, registry, shown = build
    line.ensure_spinner_running
    badge = line.visible_spinner.badge
    expect(badge.call).to eq('[job 0 main]')

    registry.add_job(kind: :sub_agent, requested_by: shown, launch: :spawn)
    expect(badge.call).to eq('[job 0 main +1]')

    owner.shown_job = registry.job(1)
    expect(badge.call).to eq('[job 1 sub_agent +1]')
  end

  it 'the idle frame is the modeline re-drawn: fixed glyph, bare, no clock' do
    line, = build
    line.ensure_idle_spinner_running
    spinner = line.visible_spinner

    expect(spinner.glyph).to eq(UI::StatusLine::IDLE_GLYPH)
    expect(spinner.bare).to be(true)
    expect(spinner.elapsed).to be_nil
    expect(spinner.frame_line).to start_with(UI::StatusLine::IDLE_GLYPH)
    expect(spinner.frame_line).to include(line.modeline_text.rstrip)
  end

  it 'the idle message counts the background work, empty with none' do
    line, _owner, registry, shown = build
    expect(line.idle_spinner_message).to eq('')

    registry.add_job(kind: :command, requested_by: shown).mark_running
    expect(line.idle_spinner_message).to eq('1 background job(s) working')
  end

  it 'the dialog frame names the ask and counts what waits behind it' do
    line, owner, = build
    head = { dialog: dialog_stub('Pick one'), job_id: 0 }
    owner.active_dialog = head
    owner.dialogs = [head, { dialog: dialog_stub('second'), job_id: 0 }]

    line.ensure_dialog_spinner_running
    frame = line.visible_spinner.frame_line

    expect(frame).to start_with(UI::StatusLine::DIALOG_GLYPH)
    expect(frame).to include('dialog: Pick one')
    expect(frame).to include('[job 0 main]')
    expect(line.visible_spinner.badge).to eq('[1 dialog(s) waiting]')
    expect(line.visible_spinner.alert).to be_nil
  end

  it 'counts the dialogs a person owes, less the one being served' do
    line, owner, registry, shown = build
    background = registry.add_job(kind: :command, requested_by: shown)
    shown.mark_awaiting(true, kind: :dialog)
    background.mark_awaiting(true, kind: :dialog)

    expect(line.outstanding_dialog_count).to eq(2)

    owner.active_dialog = { dialog: dialog_stub('x'), job_id: background.id }
    expect(line.outstanding_dialog_count).to eq(1)
  end

  it 'the action-needed marker names the count, nil when nothing waits' do
    line, _owner, registry, shown = build
    expect(line.action_needed_alert).to be_nil

    shown.mark_awaiting(true, kind: :dialog)
    expect(line.action_needed_alert).to eq('! 1 dialog needs input (/dialog)')

    other = registry.add_job(kind: :command, requested_by: shown)
    other.mark_awaiting(true, kind: :dialog)
    expect(line.action_needed_alert).to eq('! 2 dialogs need input (/dialog)')
  end

  it 'erase clears the drawn line but keeps the spinner; clear ends it' do
    line, = build
    line.ensure_spinner_running
    line.visible_spinner.render!

    expect(ui.stdout.string.scan("\r\e[2K").size).to eq(1)
    line.erase_status_line
    expect(ui.stdout.string.scan("\r\e[2K").size).to eq(2)
    expect(line.visible_spinner).not_to be_nil

    line.clear_spinner
    expect(line.spinner).to be_nil
    expect(line.visible_spinner).to be_nil
  end

  it 'draws the turn frame while the shown job owns its worker' do
    line, _owner, _registry, shown = build
    shown.mark_running
    shown.worker = Object.new

    line.show_spinner_if_waiting

    expect(line.visible_spinner.frame_line).to include('Working...')
  end

  it 'draws nothing for a live job with no worker (the resumed run)' do
    line, _owner, _registry, shown = build
    shown.mark_running

    line.show_spinner_if_waiting

    expect(line.spinner).to be_nil
    expect(ui.stdout.string).to be_empty
  end

  it 'render_status_line picks the frame: dialog wins, then turn, then idle' do
    line, owner, = build

    line.render_status_line(false)
    expect(line.visible_spinner.glyph).to eq(UI::StatusLine::IDLE_GLYPH)

    line.render_status_line(true)
    expect(line.visible_spinner.bare).to be(false)

    owner.active_dialog = { dialog: dialog_stub('Allow?'), job_id: 0 }
    owner.dialogs = [owner.active_dialog]
    line.render_status_line(true)
    expect(line.visible_spinner.frame_line)
      .to start_with(UI::StatusLine::DIALOG_GLYPH)
  end
end
