# frozen_string_literal: true

require "fileutils"
require "rbconfig"
require "time"

# Freeze diagnostic (issue #699): while a run is interactive, poll for a
# trigger file and write every thread's backtrace to a log, so a stuck input
# read can be inspected without a debugger. Opt-in: HARNESS_FREEZE_WATCHDOG=1.
class FreezeWatchdog
  TRIGGER_FILE = "dump.trigger"
  LOG_FILE     = "tmp/reline_freeze.log"

  def self.start_if_enabled(stdin: $stdin)
    return nil unless ENV["HARNESS_FREEZE_WATCHDOG"] == "1"

    new(stdin:).start
  end

  def initialize(stdin: $stdin)
    @stdin  = stdin
    @thread = nil
    # Resolved at start: a Thread's relative paths go against its OWN recorded
    # cwd, not the process cwd, so the poll must not rely on a relative name.
    @dir = Dir.pwd
  end

  def start
    @thread = Thread.new do
      loop do
        sleep 1
        dump if File.exist?(trigger_path)
      end
    rescue StandardError
      nil
    end
    self
  end

  def stop
    @thread&.kill
    @thread&.join(1)
    @thread = nil
    self
  end

  private

  def trigger_path
    File.join(@dir, TRIGGER_FILE)
  end

  def log_path
    File.join(@dir, LOG_FILE)
  end

  # The dump never writes to the console: a frozen stdin read is exactly what
  # is under investigation, and the dump must not disturb the terminal it
  # observes. The trigger file goes first so a stuck dump cannot re-trigger it.
  def dump
    File.delete(trigger_path)
    FileUtils.mkdir_p(File.dirname(log_path))
    File.write(
      log_path,
      ([environment_note] + thread_notes).join("\n\n"))
  rescue StandardError
    nil
  end

  def environment_note
    gate = defined?(Reline::IOGate) ? Reline::IOGate.class : nil
    host = RbConfig::CONFIG.fetch("host_os", "")
    [
      "frozen-input dump #{Time.now.utc.iso8601}",
      "host_os=#{host} MSYSTEM=#{ENV['MSYSTEM']} TERM=#{ENV['TERM']}",
      "stdin=#{@stdin.class} tty=#{@stdin.respond_to?(:tty?) && @stdin.tty?}",
      "reline_io_gate=#{gate}"
    ].join("\n")
  end

  def thread_notes
    Thread.list.map do |thread|
      label = thread == Thread.main ? " main" : ""
      "=== #{thread.inspect} (#{thread.status})#{label} ===\n" \
        "#{thread.backtrace&.join("\n")}"
    end
  end
end
