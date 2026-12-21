# frozen_string_literal: true

require "json"

require_relative "errors"

module Acp
  # The NDJSON transport: one JSON-RPC 2.0 message per line over a pair of IOs
  # (stdin/stdout in production, StringIO in specs). Requests are dispatched on
  # their own thread, so a slow handler (a prompt turn) cannot block the reads
  # that carry session/cancel; every write to the stream is serialized by a
  # mutex, so a handler's session/update notifications interleave safely with
  # responses. #run returns once the input ends AND every dispatched handler
  # has answered - the process must not exit mid-response.
  class Connection
    def initialize(input:, output:, agent:, logger: nil)
      @input  = input
      @output = output
      @agent  = agent
      @logger = logger
      @write_lock = Mutex.new
      @threads    = []
    end

    # Reads until EOF, then waits for the in-flight handlers.
    def run
      @input.each_line do |line|
        line = line.strip
        next if line.empty?

        dispatch(line)
      end
      @threads.each(&:join)
    end

    # Send a notification (a message with no id): what a handler emits during
    # a prompt turn as session/update.
    def notify(method, params)
      write(jsonrpc: "2.0", method:, params:)
    end

    private

    def dispatch(line)
      begin
        message = JSON.parse(line)
      rescue JSON::ParserError
        write(error_message(nil, PARSE_ERROR, "parse error"))
        return
      end

      unless message.is_a?(Hash) && message["method"].is_a?(String)
        id = message.is_a?(Hash) ? message["id"] : nil
        return write(error_message(id, INVALID_REQUEST, "invalid request"))
      end

      method = message["method"]
      params = message["params"].is_a?(Hash) ? message["params"] : {}
      # Wire-level trace: which methods a client actually sends is the first
      # thing to check when a client reports a failure (issue #756).
      @logger&.info("acp: <- #{method} (id #{message["id"].inspect})")

      # A notification (no id) gets no response; its errors are logged only.
      if message.key?("id") && !message["id"].nil?
        track { respond(message["id"], method, params) }
      else
        track { silent(method, params) }
      end
    end

    def track(&)
      @threads.reject! { |t| !t.alive? }
      @threads << Thread.new(&)
    end

    def respond(id, method, params)
      result = @agent.call(method, params)
      write(jsonrpc: "2.0", id:, result:)
    rescue Acp::Error => e
      error = { code: e.code, message: e.message }
      error[:data] = e.data unless e.data.nil?
      write(jsonrpc: "2.0", id:, error:)
    rescue StandardError => e
      @logger&.error("acp: #{method} failed: #{e.class}: #{e.message}")
      write(error_message(id, INTERNAL_ERROR, "internal error"))
    end

    def silent(method, params)
      @agent.call(method, params)
    rescue StandardError => e
      @logger&.error("acp: notification #{method} failed: #{e.class}: #{e.message}")
    end

    def error_message(id, code, message)
      { jsonrpc: "2.0", id:, error: { code:, message: } }
    end

    def write(message)
      @write_lock.synchronize do
        @output.puts(JSON.generate(message))
        @output.flush
      end
    end
  end
end
