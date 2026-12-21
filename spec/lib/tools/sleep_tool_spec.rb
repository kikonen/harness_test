# frozen_string_literal: true

require 'spec_helper'
require 'tools/sleep_tool'

RSpec.describe Tools::SleepTool do
  subject(:tool) { described_class.new(logger: Logger.new(File::NULL)) }

  it 'is the time.sleep native pause (issue #750)' do
    expect(tool.name).to eq('time.sleep')
    expect(tool.namespace).to eq('time')
  end

  it 'describes the cap and the not-a-peer-wait rule' do
    expect(tool.description).to include('300')
    expect(tool.description).to include('sub-agent')
  end

  it 'waits and returns an honest line' do
    expect(tool.execute('seconds' => 0.05)).to eq('slept 0.05s')
  end

  it 'clamps an over-cap request to the cap and says so' do
    expect(tool).to receive(:sleep).with(Tools::SleepTool::MAX_SECONDS)
    out = tool.execute('seconds' => 900)
    expect(out).to eq('slept 300s (requested 900s, capped at 300s)')
  end

  it 'rejects a non-positive or non-numeric duration' do
    expect(tool.execute('seconds' => 0)).to eq('error: seconds must be a positive number')
    expect(tool.execute('seconds' => -5)).to eq('error: seconds must be a positive number')
    expect(tool.execute('seconds' => 'soon')).to eq('error: seconds must be a positive number')
    expect(tool.execute({})).to eq('error: seconds must be a positive number')
  end

  it 'unwinds when the turn is stopped mid-sleep' do
    thread = Thread.new { tool.execute('seconds' => 30) }
    sleep 0.05
    # Thread#raise re-raises into the caller too (measured, see Worker#signal_thread):
    # the spec absorbs its own copy the way the abort path does.
    begin
      thread.raise(Worker::StopSignal)
    rescue Worker::StopSignal
      nil
    end
    expect { thread.join }.to raise_error(Worker::StopSignal)
  end
end
