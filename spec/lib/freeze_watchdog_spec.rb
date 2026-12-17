# frozen_string_literal: true

require 'spec_helper'
require 'freeze_watchdog'
require 'tmpdir'
require 'timeout'

# The freeze diagnostic (issue #699): an env-gated, trigger-file-driven thread
# dump. The polling thread must survive a frozen stdin read untouched, so the
# dump goes to a file, never to the console.
RSpec.describe FreezeWatchdog do
  around do |example|
    old = ENV.delete('HARNESS_FREEZE_WATCHDOG')
    example.run
    ENV['HARNESS_FREEZE_WATCHDOG'] = old
  end

  it 'starts nothing when the env gate is off' do
    expect(described_class.start_if_enabled).to be_nil
  end

  # The log path appears BEFORE the dump's bytes land (FreezeWatchdog writes with
  # File.write, which creates the file first), so waiting for File.exist? lets a
  # loaded runner read an empty file - the intermittent CI red this example had.
  # Poll until two reads agree and are non-empty: that is the write landing.
  def settled_dump_log
    previous = nil
    Timeout.timeout(15) do
      loop do
        sleep 0.1
        path    = FreezeWatchdog::LOG_FILE
        current = File.exist?(path) ? File.read(path) : ''
        return current if current == previous && !current.empty?
        previous = current
      end
    end
  end

  it 'dumps every thread with the main thread marked when triggered' do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        ENV['HARNESS_FREEZE_WATCHDOG'] = '1'
        watchdog = described_class.start_if_enabled(stdin: $stdin)
        expect(watchdog).to be_a(described_class)
        begin
          File.write(FreezeWatchdog::TRIGGER_FILE, '')
          log = settled_dump_log
          expect(log).to include(' main')
          expect(log).to include('host_os=')
          expect(log).to include('reline_io_gate=')
          expect(File.exist?(FreezeWatchdog::TRIGGER_FILE)).to be false
        ensure
          watchdog.stop
        end
      end
    end
  end

  it 'stop ends the polling thread' do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        ENV['HARNESS_FREEZE_WATCHDOG'] = '1'
        watchdog = described_class.start_if_enabled(stdin: $stdin)
        thread = watchdog.instance_variable_get(:@thread)
        watchdog.stop
        expect(thread.alive?).to be false
      end
    end
  end
end
