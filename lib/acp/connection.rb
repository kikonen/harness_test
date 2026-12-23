# frozen_string_literal: true

require "json"

require_relative "errors"
require_relative "thread_name"

module Acp
  # The NDJSON transport: one JSON-RPC 2.0 message per line over a pair of IOs
  # (stdin/stdout in production, StringIO in specs). Requests are dispatched on
  # their own thread, so a slow handler (a prompt turn) cannot block the reads
  # that carry session/cancel; every write to the stream is serialized by a
  # mutex, so a handler's session/update notifications interleave safely with
  # responses. #run returns once the input ends AND every dispatched handler
  # has answered - the process must not exit mid-response.
  #
  # Both directions live here. The client's REQUESTS are dispatched as before;
  # the agent's own requests (#request, today session/request_permission) go out
  # with an id of their own and come back as a message with an id and NO method,
  # which #dispatch recognises and hands to the thread that is waiting.
  class Connection
    def initialize(input:, output:, agent:, logger:)
      @input  = input
      @output = output
      @agent  = agent
      @logger = logger
      @write_lock   = Mutex.new
      @threads      = []
      @pending_lock = Mutex.new
      @pending      = {}
      @next_id      = 0
      @eof          = false
    end

    # Reads until EOF, then waits for the in-flight handlers.
    def run
      @input.each_line do |line|
        line = line.strip
        next if line.empty?

        dispatch(line)
      end
      fail_pending
      @threads.each(&:join)
    end

    # Send a notification (a message with no id): what a handler emits during
    # a prompt turn as session/update.
    def notify(method, params)
      write(jsonrpc: "2.0", method:, params:)
    end

    # Ask the CLIENT and block for its answer - the agent side of a permission
    # request. Returns the response's `result`; raises when the client answers
    # with an error, and when the connection ends first, because neither is an
    # approval.
    def request(method, params)
      id = next_id
      queue = Thread::Queue.new
      # Registered and checked as ONE step: a connection that ended in between
      # would otherwise leave this thread waiting on a queue nobody will fill.
      raise Error.new(INTERNAL_ERROR, "the connection ended") if register(id, queue)

      @logger.info("acp: -> #{method} (id #{id})")
      write(jsonrpc: "2.0", id:, method:, params:)

      message = queue.pop
      return message["result"] if message.key?("result")

      error = message["error"].is_a?(Hash) ? message["error"] : {}
      raise Error.new(
        error["code"] || INTERNAL_ERROR,
        error["message"] || "#{method} failed")
    ensure
      unregister(id)
    end

    private

    def dispatch(line)
      begin
        message = JSON.parse(line)
      rescue JSON::ParserError
        write(error_message(nil, PARSE_ERROR, "parse error"))
        return
      end

      unless message.is_a?(Hash)
        return write(error_message(nil, INVALID_REQUEST, "invalid request"))
      end

      # A response carries an id and no method: it answers one of OUR requests
      # and goes to that waiter and nowhere else.
      if message["method"].nil?
        id = message["id"]
        return write(error_message(id, INVALID_REQUEST, "invalid request")) if id.nil?

        deliver(id, message)
        return
      end

      unless message["method"].is_a?(String)
        id = message["id"]
        return write(error_message(id, INVALID_REQUEST, "invalid request"))
      end

      method = message["method"]
      params = message["params"].is_a?(Hash) ? message["params"] : {}
      # Wire-level trace: which methods a client actually sends is the first
      # thing to check when a client reports a failure (issue #756).
      @logger.info("acp: <- #{method} (id #{message["id"].inspect})")

      # A notification (no id) gets no response; its errors are logged only.
      # Either way the thread carries the request's session id, so the lines
      # its handler logs say which session wrote them.
      session_id = params["sessionId"]
      if message.key?("id") && !message["id"].nil?
        track(session_id) { respond(message["id"], method, params) }
      else
        track(session_id) { silent(method, params) }
      end
    end

    # Hand a response to the request waiting on its id. An id nobody waits on -
    # a late answer, or one answered twice - is logged and dropped.
    def deliver(id, message)
      queue = @pending_lock.synchronize { @pending.delete(id) }
      if queue.nil?
        @logger.info("acp: <- response (id #{id.inspect}) nobody waits on; dropped")
        return
      end

      @logger.info("acp: <- response (id #{id})")
      queue << message
    end

    # EOF: no answer is coming, so no thread waits forever. Every waiter wakes
    # with an error its caller has to read as a refusal.
    def fail_pending
      error = { "code" => INTERNAL_ERROR, "message" => "the connection ended" }
      @pending_lock.synchronize do
        @eof = true
        @pending.each_value { |queue| queue << { "error" => error } }
        @pending.clear
      end
    end

    def next_id
      @pending_lock.synchronize { @next_id += 1 }
    end

    def register(id, queue)
      @pending_lock.synchronize do
        @pending[id] = queue
        @eof
      end
    end

    def unregister(id)
      @pending_lock.synchronize { @pending.delete(id) }
    end

    # One thread per inbound request, named for the session it serves so the
    # handler's lines are attributable when several sessions run at once. A
    # request that names no session (initialize, session/new) gets the bare
    # prefix, which still stamps its lines.
    def track(session_id)
      @threads.reject! { |t| !t.alive? }
      @threads << Thread.new do
        Thread.current.name = ThreadName.build(session_id)
        yield
      end
    end

    def respond(id, method, params)
      result = @agent.call(method, params)
      write(jsonrpc: "2.0", id:, result:)
    rescue Acp::Error => e
      error = { code: e.code, message: e.message }
      error[:data] = e.data unless e.data.nil?
      write(jsonrpc: "2.0", id:, error:)
    rescue StandardError => e
      @logger.error("acp: #{method} failed: #{e.class}: #{e.message}")
      write(error_message(id, INTERNAL_ERROR, "internal error"))
    end

    def silent(method, params)
      @agent.call(method, params)
    rescue StandardError => e
      @logger.error("acp: notification #{method} failed: #{e.class}: #{e.message}")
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
