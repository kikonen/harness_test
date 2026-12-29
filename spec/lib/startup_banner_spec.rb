# frozen_string_literal: true

require 'spec_helper'
require 'startup_banner'
require 'system_settings'
require 'session_locator'

RSpec.describe StartupBanner do
  let(:ui) { instance_double(UI::Console) }
  let(:workdir) { Dir.mktmpdir }

  def banner(settings: SystemSettings.from_options({}), resumed: false, registry: nil, turn_engine: nil)
    described_class.new(
      ui: ui, settings: settings,
      turn_engine: turn_engine, registry: registry, resumed: resumed,
      locator: SessionLocator.new(workdir, session_id: 'abc123'))
  end

  describe '#session_log_path_display' do
    it 'is the per-session log path relative to the workdir' do
      expect(banner.send(:session_log_path_display))
        .to eq(File.join('.harness', 'logs', 'abc123-context.log'))
    end
  end

  describe '#print_resume_replay' do
    it 'prints nothing when the tail is empty' do
      buffer = double('buffer', replay_tail: [])
      registry = double('registry', foreground_buffer: buffer)

      expect(ui).not_to receive(:puts)
      banner(registry: registry).send(:print_resume_replay)
    end

    it 'draws the tail between two block rules under a header' do
      entry  = OutputBuffer::Entry.new(type: :user, origin: :user, content: 'do the thing')
      buffer = double('buffer', replay_tail: [entry])
      registry = double('registry', foreground_buffer: buffer)

      lines = []
      allow(ui).to receive(:puts) { |line = nil| lines << line }
      banner(registry: registry).send(:print_resume_replay)

      header = lines.index { |l| l.to_s.start_with?('Resumed output') }
      rule   = lines.index { |l| l.to_s.match?(/\A-+\z/) }
      expect(header).not_to be_nil
      expect(rule).not_to be_nil
      expect(lines).to include(a_string_matching(/do the thing/))
      expect(header).to be > rule
    end

    # issue #784: the resume redraw draws through the SAME posture as the
    # console, so a capped run resumes capped.
    it 'honours the reasoning cap in the resumed tail' do
      entry  = OutputBuffer::Entry.new(
        type: :plan, origin: :task,
        content: (1..12).map { |i| "thinking line #{i}" }.join("\n"))
      buffer   = double('buffer', replay_tail: [entry])
      registry = double('registry', foreground_buffer: buffer)
      settings = SystemSettings.from_options({ reasoning_lines: 4 })
      lines    = []
      allow(ui).to receive(:puts) { |line = nil| lines << line }
      banner(settings: settings, registry: registry).send(:print_resume_replay)

      expect(lines.join("\n")).to include('reasoning lines omitted')
      expect(lines.join("\n")).to include('thinking line 12')
      expect(lines.join("\n")).not_to include('thinking line 7')
    end

    it 'draws no reasoning at a cap of 0, and keeps the header' do
      entry  = OutputBuffer::Entry.new(
        type: :plan, origin: :task,
        content: (1..12).map { |i| "thinking line #{i}" }.join("\n"))
      buffer   = double('buffer', replay_tail: [entry])
      registry = double('registry', foreground_buffer: buffer)
      settings = SystemSettings.from_options({ reasoning_lines: 0 })
      lines    = []
      allow(ui).to receive(:puts) { |line = nil| lines << line }
      banner(settings: settings, registry: registry).send(:print_resume_replay)

      expect(lines.join("\n")).not_to include('thinking line')
      expect(lines.join("\n")).not_to include('plan:')
      expect(lines).to include(a_string_matching(/Resumed output/))
    end
  end

  describe '#print ordering (issue #553)' do
    it 'draws the replay before the banner on a resumed run' do
      entry  = OutputBuffer::Entry.new(type: :user, origin: :user, content: 'do the thing')
      buffer = double('buffer', replay_tail: [entry])
      registry = double('registry', foreground_buffer: buffer)
      turn_engine = double('turn engine')
      allow(turn_engine).to receive(:rules_repair_note).and_return(nil)
      allow(turn_engine).to receive(:mcp_status_notes).and_return([])
      allow(turn_engine).to receive(:logger).and_return(double(info: nil))
      allow(turn_engine).to receive(:session_manager).and_return(
        double(active_profile_name: 'm', target_display: 't'))
      allow(turn_engine).to receive(:model_config).and_return(double(base_url: 'u'))

      expect(ui).to receive(:puts).with(/^Resumed output/).ordered
      expect(ui).to receive(:puts).with(/^TurnEngine ready/).ordered
      expect(ui).to receive(:puts).at_least(:once)

      banner(resumed: true, registry: registry, turn_engine: turn_engine).print
    end

    # issue #527: the pid is printed because the case it serves is a run that has to
    # be killed from outside, so it belongs with the other run-identity facts.
    it 'prints the process id after the session line' do
      turn_engine = double('turn engine')
      allow(turn_engine).to receive(:rules_repair_note).and_return(nil)
      allow(turn_engine).to receive(:mcp_status_notes).and_return([])
      allow(turn_engine).to receive(:logger).and_return(double(info: nil))
      allow(turn_engine).to receive(:session_manager).and_return(
        double(active_profile_name: 'm', target_display: 't'))
      allow(turn_engine).to receive(:model_config).and_return(double(base_url: 'u'))

      lines = []
      allow(ui).to receive(:puts) { |line = nil| lines << line }
      banner(turn_engine: turn_engine).print

      session_line = lines.index { |l| l.to_s.start_with?('Session: abc123') }
      expect(lines[session_line + 1]).to eq("Process: #{Process.pid}")
    end

    it 'skips the replay when resume_replay_on_startup is false' do
      entry  = OutputBuffer::Entry.new(type: :user, origin: :user, content: 'do the thing')
      buffer = double('buffer', replay_tail: [entry])
      registry = double('registry', foreground_buffer: buffer)
      s = SystemSettings.from_options(resume_replay_on_startup: false)
      turn_engine = double('turn engine')
      allow(turn_engine).to receive(:rules_repair_note).and_return(nil)
      allow(turn_engine).to receive(:mcp_status_notes).and_return([])
      allow(turn_engine).to receive(:logger).and_return(double(info: nil))
      allow(turn_engine).to receive(:session_manager).and_return(
        double(active_profile_name: 'm', target_display: 't'))
      allow(turn_engine).to receive(:model_config).and_return(double(base_url: 'u'))

      allow(ui).to receive(:puts)
      banner(resumed: true, registry: registry, turn_engine: turn_engine, settings: s).print

      expect(ui).not_to have_received(:puts).with(/^Resumed output/)
      expect(ui).to have_received(:puts).with(/^TurnEngine ready/)
    end
  end
end
