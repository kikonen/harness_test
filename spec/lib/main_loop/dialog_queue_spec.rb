# frozen_string_literal: true

require 'logger'
require 'main_loop'
require 'input_path'
require 'job_registry'
require 'system_settings'
require 'ui/console'
require 'stringio'

# The loop's system-half writer: the queue specs never trigger a save beat,
# and this is the smallest that answers.
class DialogQueueSaver
  def save_system_half = nil
end

# MainLoop::DialogQueue: the run's dialogs in ONE priority list (#778) - who
# asked, which ask is on screen, and how an ask is announced, walked, answered,
# kept as a draft and abandoned. A spec drives the queue through the loop's
# facade verbs on a real loop: the queue is MainLoop's collaborator, and the
# facade is the surface the tick, the abort and the /dialog command use.
RSpec.describe MainLoop::DialogQueue do
  let(:logger) { Logger.new(File::NULL) }
  let(:settings) do
    SystemSettings.from_options({ auto_save: true, output_palette: 'none' })
  end
  let(:stdout) { StringIO.new }
  let(:ui) { UI::Console.new(stdout:, stdin: StringIO.new) }
  let(:input_path) { InputPath.new(ui:, logger:) }
  let(:registry) do
    r = JobRegistry.new(logger:)
    r.add_job(kind: :main)
    r.add_job(kind: :sub_agent)
    r
  end
  let(:main) { registry.foreground_job }
  let(:background) { registry.job(1) }
  let(:commands) do
    c = Object.new
    c.define_singleton_method(:dispatch) { |_text, **| :text }
    c
  end

  def build_loop
    MainLoop.new(registry:, ui:, commands:, input_path:,
                 system_saver: DialogQueueSaver.new, settings:, logger:)
  end

  # A dialog whose console I/O is canned (the main_loop_spec shape): the header
  # prints a marker, so "the head is on screen" is observable in the output.
  def dialog_double(answer, title: 'Pick one')
    sink = stdout
    d = Object.new
    d.define_singleton_method(:grant?) { false }
    d.define_singleton_method(:title) { title }
    d.define_singleton_method(:perform_direct) { |_ui| answer }
    d.define_singleton_method(:render_header) { |_ui| sink.puts("[header: #{title}]") }
    d.define_singleton_method(:resolve_choice) { |_res, _ui| [true, answer] }
    d.define_singleton_method(:source=) { |_v| nil }
    d
  end

  # The dialog mode reads through the run's ONE input path: the stub answers
  # the given results in order (default: one submitted choice line).
  def stub_dialog_input(loop_, *results)
    results = [UI::Editor::EDITOR_RESULT.new('1', :submitted)] if results.empty?
    allow(loop_.input_path).to receive(:read) { results.shift }
  end

  describe 'the queue' do
    it 'puts a second ask behind the served one and says so' do
      loop_ = build_loop
      loop_.start_dialog(main.id, dialog_double('first'))
      loop_.hold_dialog(background, dialog_double('second'))

      expect(loop_.dialogs.size).to eq(2)
      expect(loop_.active_dialog[:job_id]).to eq(main.id)
      expect(stdout.string).to include('held behind the open dialog')
      expect(stdout.string).to include('/dialog reaches it')
    end

    it 'presents the head: a new ask puts its header on screen' do
      loop_ = build_loop
      loop_.start_dialog(main.id, dialog_double('first', title: 'Allow?'))

      expect(stdout.string).to include('[header: Allow?]')
    end

    it 'replays a background ask\'s job context so it is answerable' do
      loop_ = build_loop
      loop_.start_dialog(background.id, dialog_double('confirm'))

      expect(stdout.string).to include('needs your input')
    end

    it 'mirrors the queue in dialog_waiting?' do
      loop_ = build_loop
      expect(loop_.dialog_waiting?).to be false

      loop_.start_dialog(background.id, dialog_double('x'))
      expect(loop_.dialog_waiting?).to be true
    end
  end

  describe 'the entry shape' do
    it 'carries job_id, dialog, draft and read_now from the start' do
      loop_ = build_loop
      loop_.start_dialog(background.id, dialog_double('x'))
      entry = loop_.dialogs.first

      expect(entry.keys).to contain_exactly(:job_id, :dialog, :draft, :read_now)
      expect(entry[:job_id]).to eq(background.id)
      expect(entry[:draft]).to be_nil
      expect(entry[:read_now]).to be false
    end
  end

  describe '#rotate_dialog' do
    it 'walks next and prev, answering the entry now served' do
      loop_ = build_loop
      loop_.start_dialog(main.id, dialog_double('first'))
      loop_.hold_dialog(background, dialog_double('second'))

      expect(loop_.rotate_dialog(1)[:job_id]).to eq(background.id)
      expect(loop_.active_dialog[:job_id]).to eq(background.id)
      expect(loop_.rotate_dialog(-1)[:job_id]).to eq(main.id)
      expect(loop_.active_dialog[:job_id]).to eq(main.id)
    end

    it 'refuses to walk a queue of one' do
      loop_ = build_loop
      loop_.start_dialog(background.id, dialog_double('x'))

      expect(loop_.rotate_dialog(1)).to be_nil
    end

    it 'keeps a displaced dialog\'s draft' do
      loop_ = build_loop
      loop_.start_dialog(background.id, dialog_double('first'))
      loop_.hold_dialog(main, dialog_double('second'))
      loop_.dialogs.first[:draft] = 'half typed'

      loop_.rotate_dialog(1)
      expect(loop_.dialogs.last[:draft]).to eq('half typed')
    end
  end

  describe 'the read request' do
    it 'marks the head for a read when the user asks' do
      loop_ = build_loop
      loop_.start_dialog(background.id, dialog_double('x'))

      expect(loop_.dialog_read_requested?).to be false
      loop_.request_dialog_read
      expect(loop_.dialog_read_requested?).to be true
    end

    it 'dies with its entry, so a later dialog is not pre-marked' do
      loop_ = build_loop
      loop_.start_dialog(background.id, dialog_double('first'))
      loop_.hold_dialog(main, dialog_double('second'))
      loop_.request_dialog_read

      loop_.drop_head
      expect(loop_.dialog_read_requested?).to be false
      expect(loop_.active_dialog[:job_id]).to eq(main.id)
    end
  end

  describe '#service_active_dialog' do
    it 'EOF cancels with CANCEL_VALUE and routes it to the asking job' do
      loop_ = build_loop
      stub_dialog_input(loop_, UI::Editor::EDITOR_RESULT.new('', :eof))
      loop_.start_dialog(background.id, dialog_double('x'))

      loop_.service_active_dialog
      expect(background.take_value(0)).to eq(UI::Dialog::CANCEL_VALUE)
      expect(loop_.dialog_waiting?).to be false
    end

    it 'keeps an editor round-trip as the draft and leaves the dialog open' do
      loop_ = build_loop
      stub_dialog_input(loop_, UI::Editor::EDITOR_RESULT.new('half typed', :edited))
      loop_.start_dialog(background.id, dialog_double('x'))

      loop_.service_active_dialog
      expect(loop_.dialog_waiting?).to be true
      expect(loop_.active_dialog[:draft]).to eq('half typed')
      expect(background.take_value(0)).to be_nil
    end

    it 'lets a dispatched command run and keeps the dialog open' do
      ran = []
      recorder = Object.new
      recorder.define_singleton_method(:dispatch) do |text, **|
        ran << text
        :ran
      end
      loop_ = MainLoop.new(registry:, ui:, commands: recorder, input_path:,
                           system_saver: DialogQueueSaver.new, settings:, logger:)
      stub_dialog_input(loop_, UI::Editor::EDITOR_RESULT.new('/jobs', :submitted))
      loop_.start_dialog(background.id, dialog_double('x'))

      loop_.service_active_dialog
      expect(ran).to eq(['/jobs'])
      expect(loop_.dialog_waiting?).to be true
    end

    it 'drops a stale head whose asking job the registry no longer knows' do
      loop_ = build_loop
      loop_.start_dialog(99, dialog_double('x'))

      loop_.service_active_dialog
      expect(loop_.dialog_waiting?).to be false
    end

    it 'drops a stale head whose worker is alive but no longer awaiting' do
      loop_ = build_loop
      worker = Object.new
      allow(worker).to receive(:alive?).and_return(true)
      background.worker = worker
      allow(loop_.input_path).to receive(:read)
      loop_.start_dialog(background.id, dialog_double('x'))

      loop_.service_active_dialog
      expect(loop_.dialog_waiting?).to be false
      expect(loop_.input_path).not_to have_received(:read)
    end
  end

  describe '#escalate_background_dialog' do
    it 'replays the job\'s work, asks directly and routes the answer' do
      loop_ = build_loop
      loop_.escalate_background_dialog(background, dialog_double('confirmed'))

      expect(background.take_value(0)).to eq('confirmed')
      expect(stdout.string).to include('needs your input')
    end

    it 'takes an integer id and refuses an unknown or finished job' do
      loop_ = build_loop
      asked = false
      d = dialog_double('confirmed')
      d.define_singleton_method(:perform_direct) { |_ui| asked = true; 'confirmed' }

      loop_.escalate_background_dialog(99, d)
      background.finish('done')
      loop_.escalate_background_dialog(background.id, d)

      expect(asked).to be false
    end
  end

  describe '#dialog_title' do
    it 'trims the title to its first line' do
      loop_ = build_loop
      d = dialog_double('x', title: "Allow this?\nwith a detail line")

      expect(loop_.dialog_title(d)).to eq('Allow this?')
    end
  end
end
