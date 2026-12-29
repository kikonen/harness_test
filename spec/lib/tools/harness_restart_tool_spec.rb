# frozen_string_literal: true

require 'spec_helper'
require 'tools/harness_restart_tool'
require 'system_settings'

# harness.restart records the relaunch request (and the model's note for the
# restarted run) on the run-wide settings and nothing else: ending the run is
# CommandHandler#exiting?'s reading of the flag (command_handler_spec), the
# exit status and handoff file are CLI's (cli_spec).
RSpec.describe Tools::HarnessRestartTool do
  def build(settings = SystemSettings.from_options({}))
    [described_class.new(settings, logger: Logger.new(File::NULL)), settings]
  end

  it 'is offered under the turn_engine namespace, with only the optional note' do
    tool, = build

    expect(tool.name).to eq('harness.restart')
    expect(tool.parameters[:properties].keys).to eq([:note])
    expect(tool.parameters[:required]).to be_empty
  end

  it 'marks the request on the settings and names itself as the reason' do
    tool, settings = build

    tool.execute({})

    expect(settings.relaunch_requested?).to be true
    expect(settings.relaunch_reason).to eq('harness.restart')
    expect(settings.relaunch_note).to be_nil
  end

  it 'carries the model note for the restarted run' do
    tool, settings = build

    tool.execute({ 'note' => "mid-rebase of #42; re-run bin/rspec first" })

    expect(settings.relaunch_note).to eq('mid-rebase of #42; re-run bin/rspec first')
  end

  it 'treats a blank note as none' do
    tool, settings = build

    tool.execute({ 'note' => '   ' })

    expect(settings.relaunch_note).to be_nil
  end

  it 'answers with what will happen, including the no-launcher fallback' do
    tool, = build

    out = tool.execute({})

    expect(out).to include('re-enters it on the current code')
    expect(out).to include('resume it by hand')
  end
end
