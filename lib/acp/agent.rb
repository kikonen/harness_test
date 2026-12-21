# frozen_string_literal: true

require "securerandom"

require_relative "errors"
require_relative "mcp_servers"

module Acp
  # The ACP v1 method surface over an injected bridge. The Agent owns the
  # protocol bookkeeping (version negotiation, the session map, error shapes);
  # the bridge is the harness-side adapter that runs a prompt turn and emits
  # session/update notifications - kept out of this class so the protocol can
  # be spec'd without a harness and the harness wiring without a protocol.
  #
  # The bridge responds to:
  #
  #   prompt(session_id:, cwd:, mcp_servers:, blocks:, &emit) -> stop_reason
  #   cancel(session_id:)
  #
  # emit.call(update) is invoked with one session/update payload hash for the
  # session (agent_message_chunk, tool_call, ...).
  class Agent
    PROTOCOL_VERSION = 1
    AGENT_NAME       = "harness"
    AGENT_TITLE      = "harness_test"
    AGENT_VERSION    = "0.1.0"

    def initialize(bridge: nil, notify: nil, logger: nil)
      @bridge = bridge
      @notify = notify
      @logger = logger
      @sessions      = {}
      @sessions_lock = Mutex.new
    end

    def call(method, params)
      case method
      when "initialize"     then handle_initialize
      when "session/new"    then handle_session_new(params)
      when "session/prompt" then handle_session_prompt(params)
      when "session/cancel" then handle_session_cancel(params)
      else
        raise Error.new(METHOD_NOT_FOUND, "method not found: #{method}")
      end
    end

    private

    # The spec: answer with the requested version when supported, else with
    # the latest the agent supports. v1 is the only version this agent speaks.
    def handle_initialize
      {
        protocolVersion: PROTOCOL_VERSION,
        agentCapabilities: {
          loadSession: false,
          promptCapabilities: { image: false, embeddedContext: false },
          # The gem's HTTP transport serves both remote shapes (the server
          # connection comment in lib/mcp/server_connection.rb), so both are
          # advertised: a client may publish http or sse servers.
          mcpCapabilities: { http: true, sse: true }
        },
        agentInfo: {
          name: AGENT_NAME, title: AGENT_TITLE, version: AGENT_VERSION
        },
        authMethods: []
      }
    end

    def handle_session_new(params)
      cwd = params["cwd"]
      # Lenient by design: a client that omits the cwd (or names one that is
      # not a directory) gets the process's own. Refusing the session would
      # fail the whole connection over a field the agent can answer itself.
      unless cwd.is_a?(String) && File.directory?(cwd)
        cwd = Dir.pwd
      end

      # The client's MCP servers join the run's declared set (the bridge
      # registers them before the session's job is built); a malformed entry
      # is skipped with a warning rather than failing the session.
      servers, skipped = McpServers.normalize(params["mcpServers"])
      skipped.each do |entry|
        @logger&.warn(
          "acp: ignoring mcpServer #{entry[:name].inspect}: #{entry[:reason]}")
      end

      session_id = SecureRandom.uuid
      @sessions_lock.synchronize do
        @sessions[session_id] = { cwd:, mcp_servers: servers }
      end
      { sessionId: session_id }
    end

    def handle_session_prompt(params)
      session_id = params["sessionId"]
      session = @sessions_lock.synchronize { @sessions[session_id] }
      if session.nil?
        raise Error.new(INVALID_PARAMS, "unknown session: #{session_id}")
      end

      blocks = params["prompt"]
      unless blocks.is_a?(Array)
        raise Error.new(INVALID_PARAMS, "prompt must be an array of blocks")
      end
      raise Error.new(INTERNAL_ERROR, "no bridge is wired") if @bridge.nil?

      emit = lambda do |update|
        @notify&.call("session/update", { sessionId: session_id, update: })
      end
      stop_reason =
        @bridge.prompt(
          session_id:, cwd: session[:cwd],
          mcp_servers: session[:mcp_servers],
          blocks:,
          &emit)
      { stopReason: stop_reason.to_s }
    end

    def handle_session_cancel(params)
      session_id = params["sessionId"]
      known = @sessions_lock.synchronize { @sessions.key?(session_id) }
      raise Error.new(INVALID_PARAMS, "unknown session: #{session_id}") unless known

      @bridge&.cancel(session_id)
      {}
    end
  end
end
