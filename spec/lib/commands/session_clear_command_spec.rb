# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'job_registry'
require 'commands/session_clear_command'

RSpec.describe Commands::SessionClearCommand do
  def run_command
    cleared = 0
    session = Object.new
    session.define_singleton_method(:clear) { cleared += 1 }
    turn_engine = Object.new
    turn_engine.define_singleton_method(:session) { session }
    stdout = StringIO.new
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, turn_engine:)
    described_class.new(registry:, file_list: nil,
                        ui: UI::Console.new(stdout: stdout)).handle('')
    [stdout.string, cleared]
  end

  # /clear (access grants) and /session-clear (conversation) are different
  # lists; this one must reset the session and say so, nothing else.
  it 'clears the conversation exactly once' do
    _out, cleared = run_command

    expect(cleared).to eq(1)
  end

  it 'says the history was reset, not the saved file' do
    out, _ = run_command

    expect(out).to include('Session cleared')
    expect(out).to include('conversation history reset')
    expect(out).not_to include('file')
  end

  it 'propagates a session failure rather than confirming a clear that never happened' do
    session = Object.new
    session.define_singleton_method(:clear) { raise TurnEngineError, 'session locked' }
    turn_engine = Object.new
    turn_engine.define_singleton_method(:session) { session }
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, turn_engine:)
    cmd = described_class.new(registry:, file_list: nil,
                              ui: UI::Console.new(stdout: StringIO.new))

    expect { cmd.handle('') }.to raise_error(TurnEngineError, /session locked/)
  end

  it 'declares its HELP entry in the session group' do
    help = described_class::HELP

    expect(help.usage).to eq('session-clear')
    expect(help.group).to eq(:session)
    expect(help.see_also).to include('session')
  end
end
