# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'job_registry'
require 'system_settings'
require 'commands/reasoning_command'

# issue #98: /reasoning shows the reasoning text of the last response, which
# is otherwise only visible in .harness/sessions/<session-id>/harness.log.
# issue #784: with a word or a count it ALSO sets the display posture - how many
# lines of reasoning one plan: entry may take, saved with the session.
RSpec.describe Commands::ReasoningCommand do
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }

  # A minimal stand-in for Harness providing only what the command uses.
  let(:harness) do
    Class.new do
      attr_reader :session

      def initialize(session)
        @session = session
      end
    end.new(session)
  end

  # Commands write to an explicit stream (TUI-ready), so the spec supplies a
  # StringIO and reads it back instead of swapping $stdout.
  def run_command
    io      = StringIO.new
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, harness:)
    command = described_class.new(registry:, file_list: nil, ui: UI::Console.new(stdout: io))
    command.handle('')
    io.string
  end

  # The posture forms need a settings object (the bare dump does not). Returns
  # the output AND the settings, so a spec can assert both what was printed and
  # what the posture became.
  def run_posture(args, settings)
    io = StringIO.new
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, harness:)
    described_class.new(registry:, file_list: nil, settings:,
                        ui: UI::Console.new(stdout: io)).handle(args)
    [io.string, settings]
  end

  describe 'the bare form (issue #98)' do
    it 'prints the reasoning of the last response' do
      session.record_reasoning("Let me think about this step by step.\nFirst, check the file.")

      out = run_command

      expect(out).to include('Reasoning for the last response')
      expect(out).to include('Let me think about this step by step.')
      expect(out).to include('First, check the file.')
    end

    it 'reports no reasoning when the model did not return any' do
      expect(run_command).to match(/No reasoning to show yet/)
    end

    it 'treats empty or whitespace-only reasoning as absent' do
      session.record_reasoning('   ')

      expect(run_command).to match(/No reasoning to show yet/)
    end

    it 'clears the stored reasoning when the session is cleared' do
      session.record_reasoning('some thinking')
      session.clear

      expect(session.last_reasoning).to be_nil
    end
  end

  describe 'the display posture (issue #784)' do
    it 'reasoning off sets the cap to 0 and says what it means' do
      out, s = run_posture('off', SystemSettings.from_options({}))

      expect(s.reasoning_lines).to eq(0)
      expect(out).to include('[reasoning: OFF]')
      expect(out).to include('No reasoning is drawn')
      expect(out).to include('The record keeps every entry either way')
    end

    it 'reasoning on removes the cap' do
      out, s = run_posture('on', SystemSettings.from_options({ reasoning_lines: 6 }))

      expect(s.reasoning_lines).to be_nil
      expect(out).to include('[reasoning: NO CAP]')
      expect(out).to include('drawn in full')
    end

    it 'a count caps each entry at that many lines' do
      out, s = run_posture('12', SystemSettings.from_options({}))

      expect(s.reasoning_lines).to eq(12)
      expect(out).to include('[reasoning: 12 LINES]')
    end

    it 'reasoning 0 is the off form' do
      _, s = run_posture('0', SystemSettings.from_options({}))

      expect(s.reasoning_lines).to eq(0)
    end

    it 'status reports the cap without changing it' do
      out, s = run_posture('status', SystemSettings.from_options({}))

      expect(out).to include('[reasoning: NO CAP]')
      expect(s.reasoning_lines).to be_nil

      _, s = run_posture('5', s)
      out, s = run_posture('status', s)

      expect(out).to include('[reasoning: 5 LINES]')
      expect(s.reasoning_lines).to eq(5)
    end

    it 'shows the usage for a word that is neither posture nor count' do
      out, s = run_posture('banana', SystemSettings.from_options({}))

      expect(out).to include('usage: /reasoning [on|off|<lines>|status]')
      expect(out).to include('/reasoning off')
      expect(s.reasoning_lines).to be_nil
    end

    it 'refuses to set the posture when the command has no settings' do
      io = StringIO.new
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main, harness:)
      described_class.new(registry:, file_list: nil,
                          ui: UI::Console.new(stdout: io)).handle('off')

      expect(io.string).to include('no settings')
    end
  end

  # The /help copy: every form the handler accepts must be listed, and every
  # note must hang off a listed form (doc/command_help_design.md).
  describe 'HELP (the /help copy)' do
    it 'lists every form the handler accepts' do
      help = described_class::HELP

      expect(help.usage).to eq('reasoning [on|off|<lines>|status]')
      expect(help.forms).to eq(['reasoning', 'reasoning on', 'reasoning off',
                                'reasoning <lines>', 'reasoning status'])
      expect(help.form_notes.keys).to all(satisfy { |k| help.forms.include?(k) })
    end
  end
end
