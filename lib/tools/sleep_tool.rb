# frozen_string_literal: true

require_relative "../tool"

module Tools
  # A native pause (issue #750): blocks the calling worker for a bounded
  # number of seconds and returns - no shell process, no consent path. The
  # wait is a plain Kernel#sleep on the worker thread, so a turn's abort
  # unwinds it: Worker#abort raises StopSignal into the thread, which
  # interrupts the sleep, and ToolCallRunner rescues only StandardError.
  # For a genuine fixed pause (a rate limit, a cooldown); waiting on a peer
  # is the delivery-wake path - end the turn and the peer's answer wakes the
  # worker - never a sleep. Design: doc/sleep_tool_design.md
  class SleepTool < Tool
    # A cap in the low minutes: a wrong value stays a pause, not a stall.
    # An over-cap request is clamped, and the return says so.
    MAX_SECONDS = 300

    def initialize(logger:)
      super(
        name: "time.sleep",
        description: "Blocks the calling worker for a fixed number of seconds " \
          "and returns - a native pause for a genuine wait (a rate limit, a " \
          "cooldown, letting a poll settle). No shell process, no consent " \
          "dialog. Capped at #{MAX_SECONDS} seconds; longer requests are " \
          "clamped to the cap. NOT the way to wait on a sub-agent: a peer's " \
          "answer or finish wakes an idle worker by itself, so end the turn " \
          "and be woken instead - never sleep as a 'wait for my peer' move.",
        parameters: {
          type: "object",
          properties: {
            seconds: {
              type: "number",
              description: "How many seconds to wait (capped at #{MAX_SECONDS})"
            }
          },
          required: ["seconds"]
        },
        logger:)
    end

    def execute(args)
      seconds = args["seconds"]
      unless seconds.is_a?(Numeric) && seconds.positive?
        return "error: seconds must be a positive number"
      end

      capped = seconds > MAX_SECONDS
      wait   = capped ? MAX_SECONDS : seconds
      announce(wait)
      sleep(wait)
      return "slept #{wait}s" unless capped

      "slept #{wait}s (requested #{seconds}s, capped at #{MAX_SECONDS}s)"
    end

    private

    # The wait on the status head - the one universal channel (#747): the
    # runner's announce already names the tool, this names the duration.
    def announce(wait)
      Worker.emit(
        :spinner_detail,
        origin: name,
        content: { message: "sleep: #{wait}s" })
    end
  end
end
