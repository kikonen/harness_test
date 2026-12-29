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
  #   open_session(session_id, cwd, mcp_servers)
  #   config_options(session_id = nil) -> [option hash]
  #   set_config_option(session_id, config_id, value) -> [option hash]
  #   prompt(session_id:, cwd:, mcp_servers:, blocks:, &emit) -> stop_reason
  #   cancel(session_id:)
  #
  # emit.call(update) is invoked with one session/update payload hash for the
  # session (agent_message_chunk, tool_call, ...).
  class Agent
    PROTOCOL_VERSION = 1
    AGENT_NAME       = "harness"
    AGENT_TITLE      = "harness_test"
    AGENT_VERSION    = "0.6.0"

    def initialize(bridge:, notify:, logger:)
      @bridge = bridge
      @notify = notify
      @logger = logger
      @sessions      = {}
      @sessions_lock = Mutex.new
    end

    def call(method, params)
      case method
      when "initialize" then handle_initialize(params)
      when "session/new" then handle_session_new(params)
      when "session/load" then handle_session_load(params)
      when "session/options" then handle_session_options(params)
      when "session/set_config_option" then handle_set_config_option(params)
      when "session/prompt" then handle_session_prompt(params)
      when "session/cancel" then handle_session_cancel(params)
      else
        raise Error.new(METHOD_NOT_FOUND, "method not found: #{method}")
      end
    end

    private

    # The spec: answer with the requested version when supported, else with
    # the latest the agent supports. v1 is the only version this agent speaks.
    def handle_initialize(params)
      note_client_capabilities(params)
      {
        protocolVersion: PROTOCOL_VERSION,
        agentCapabilities: {
          loadSession: true,
          promptCapabilities: { image: false, embeddedContext: false },
          # The session-level config selectors: the client may read them with
          # session/options and set them on session/new and mid-session.
          sessionCapabilities: { options: {} },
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

    # The client's elicitation support decides whether a dialog a permission
    # cannot carry may go to the client as a form at all: the spec forbids asking
    # for a mode the client did not advertise.
    def note_client_capabilities(params)
      caps = params.is_a?(Hash) ? params["clientCapabilities"] : nil
      elicit = caps.is_a?(Hash) ? caps["elicitation"] : nil
      form = elicit.is_a?(Hash) && !elicit["form"].nil?
      @bridge.elicitation_form_supported = form
    end

    def handle_session_new(params)
      cwd = resolve_cwd(params["cwd"])

      # The client's MCP servers join the run's declared set (the bridge
      # registers them when the session opens, before its job is built); a
      # malformed entry is skipped with a warning rather than failing the
      # session.
      servers, skipped = McpServers.normalize(params["mcpServers"])
      skipped.each do |entry|
        @logger.warn(
          "acp: ignoring mcpServer #{entry[:name].inspect}: #{entry[:reason]}")
      end

      # Schema-checked BEFORE the session exists: a malformed configOptions
      # entry refuses the whole request without leaving a session behind.
      entries = checked_config_entries(params["configOptions"])

      session_id = SecureRandom.uuid
      @sessions_lock.synchronize do
        @sessions[session_id] = { cwd:, mcp_servers: servers }
      end
      @bridge.open_session(session_id, cwd, servers)
      apply_config_entries(session_id, entries)

      result = { sessionId: session_id }
      options = @bridge.config_options(session_id)
      result[:configOptions] = options unless options.empty?
      result
    end

    # The spec: restore a session this agent served before, replay its WHOLE
    # conversation as session/update entries, and only then answer. The answer
    # carries no sessionId - the client named it - and may carry the options the
    # restored session actually has. An id this agent never mapped is -32002:
    # there is nothing to hand back.
    def handle_session_load(params)
      session_id = params["sessionId"]
      unless session_id.is_a?(String) && !session_id.empty?
        raise Error.new(INVALID_PARAMS, "sessionId is required")
      end

      cwd = resolve_cwd(params["cwd"])
      servers, skipped = McpServers.normalize(params["mcpServers"])
      skipped.each do |entry|
        @logger.warn(
          "acp: ignoring mcpServer #{entry[:name].inspect}: #{entry[:reason]}")
      end

      # Schema-checked BEFORE anything is restored, as on session/new: a
      # malformed entry refuses the request without leaving a session behind.
      entries = checked_config_entries(params["configOptions"])

      emit = lambda do |update|
        @notify.call("session/update", { sessionId: session_id, update: })
      end
      @bridge.load_session(session_id, cwd, servers, &emit)

      @sessions_lock.synchronize do
        @sessions[session_id] = { cwd:, mcp_servers: servers }
      end
      apply_config_entries(session_id, entries)

      result = {}
      options = @bridge.config_options(session_id)
      result[:configOptions] = options unless options.empty?
      result
    end

    # What a session would start with (no sessionId), or what an existing one
    # carries (sessionId): answered WITHOUT creating, resuming or changing
    # anything - the client shows its selectors before the first prompt. The
    # bridge reads the run's profile catalogue; no MCP server is touched.
    def handle_session_options(params)
      session_id = params["sessionId"]
      unless session_id.nil?
        known = @sessions_lock.synchronize { @sessions.key?(session_id) }
        unless known
          raise Error.new(RESOURCE_NOT_FOUND, "unknown session: #{session_id}")
        end
      end

      { configOptions: @bridge.config_options(session_id) }
    end

    # The client changed one option (idle or mid-turn): the bridge applies it
    # and answers with the COMPLETE option list, the shape the spec requires.
    def handle_set_config_option(params)
      session_id = params["sessionId"]
      known = @sessions_lock.synchronize { @sessions.key?(session_id) }
      unless known
        raise Error.new(INVALID_PARAMS, "unknown session: #{session_id}")
      end

      {
        configOptions: @bridge.set_config_option(
          session_id, params["configId"], params["value"])
      }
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

      emit = lambda do |update|
        @notify.call("session/update", { sessionId: session_id, update: })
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

      @bridge.cancel(session_id)
      {}
    end

    # Lenient by design: a client that omits the cwd (or names one that is
    # not a directory) gets the process's own. Refusing the session would
    # fail the whole connection over a field the agent can answer itself.
    def resolve_cwd(cwd)
      return cwd if cwd.is_a?(String) && File.directory?(cwd)

      Dir.pwd
    end

    # The spec's schema rules for session/new configOptions: every entry a
    # hash with a configId, no configId twice, and a value matching the
    # entry's declared type (select -> String, boolean -> true/false). A
    # schema violation refuses the request; an entry valid in shape but
    # naming an option or value the agent cannot apply is ignored at apply
    # time instead.
    def checked_config_entries(field)
      return [] if field.nil?
      unless field.is_a?(Array)
        raise Error.new(INVALID_PARAMS, "configOptions must be an array")
      end

      seen = {}
      field.each do |entry|
        unless entry.is_a?(Hash)
          raise Error.new(INVALID_PARAMS, "configOptions entries must be objects")
        end

        config_id = entry["configId"]
        unless config_id.is_a?(String) && !config_id.empty?
          raise Error.new(INVALID_PARAMS, "configOptions entries need a configId")
        end
        if seen.key?(config_id)
          raise Error.new(
            INVALID_PARAMS,
            "duplicate configId in configOptions: #{config_id}")
        end
        seen[config_id] = true
        check_config_value(entry, config_id)
      end
      field
    end

    def check_config_value(entry, config_id)
      type  = entry.fetch("type", "select")
      value = entry["value"]
      ok =
        case type
        when "boolean" then [true, false].include?(value)
        else value.is_a?(String)
        end
      return if ok

      raise Error.new(
        INVALID_PARAMS,
        "configOptions entry #{config_id.inspect} needs a " \
          "#{type} value")
    end

    # Applies the initial option values in list order, as if the client had
    # called session/set_config_option once per entry. An entry the bridge
    # cannot apply (unknown option, value not allowed) is ignored with a
    # warning - the option keeps its default - never a failed session.
    def apply_config_entries(session_id, entries)
      entries.each do |entry|
        @bridge.set_config_option(session_id, entry["configId"], entry["value"])
      rescue Acp::Error
        @logger.warn(
          "acp: ignoring initial config option " \
            "#{entry["configId"].inspect}: not applicable in this session")
      end
    end
  end
end
