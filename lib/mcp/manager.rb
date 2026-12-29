# frozen_string_literal: true

require_relative "server_connection"
require_relative "connection_pool"
require_relative "tool_adapter"
require_relative "../error_text"

module Mcp
  # Owns everything MCP-side for one run (issue #48): the declared servers,
  # their live connections (spawned subprocess or remote endpoint), the tools
  # they contribute to the registry, and the startup notes the banner reports.
  # The run owner (TurnEngineFactory) builds ONE and shares it with every job
  # TurnEngine (#687), so the MCP machinery does not live in any one TurnEngine.
  #
  # Opt-in: #load returns before the `mcp` gem is required when no servers are
  # configured, so a run without MCP servers never loads it.
  #
  # CONCURRENCY (issue #548): each connected server gets its own ConnectionPool
  # (size 1 today). Tools borrow from their server's pool, so a concurrent call to
  # one server serializes on that server's connection while a call to another
  # server never waits. A run has ONE Manager shared by every job TurnEngine.
  class Manager
    # One declared server as this run actually reached it: the transport kind and
    # its target, whether it connected, and WHICH tools it contributed. This is
    # what /mcp prints (issue #405) and what the session saves, so a resumed run
    # can say whether the saved conversation's MCP tools exist in this one.
    ServerState = Struct.new(
      :name,
      :transport,
      :target,
      :connected,
      :tool_names,
      :error,
      :enabled,
      keyword_init: true)

    attr_reader :status_notes, :servers

    attr_reader :logger

    def initialize(logger:)
      @logger       = logger
      @status_notes = []
      @servers      = []
      # One ConnectionPool per connected server, keyed by name. The pool owns the
      # connection(s), so close walks the pools rather than a flat connection list.
      @pools        = {}
      # The tools/list answer each connected server gave: a second registry of
      # this run registers those tools instead of reconnecting (#687).
      @tool_sets    = {}
    end

    # The pool a connected server's tools borrow from (nil for a server that never
    # connected). Exposed so a caller can reason about a server's concurrency.
    def pool(name)
      @pools[name]
    end

    # Connect each declared server and register its tools into the registry.
    # A server that fails to start degrades to a status note rather than
    # crashing the run; a tool whose name collides with a built-in is skipped
    # (the built-in wins) and reported.
    def load(registry, servers)
      servers = Array(servers)
      return if servers.empty?

      # A server the config disabled is never reached: no spawn, no handshake. It
      # is still RECORDED, so /mcp can say "disabled" instead of the server
      # simply not existing - and the gem is not loaded when nothing is left.
      active, disabled = servers.partition { |server| server[:enabled] != false }
      disabled.each do |server|
        # One state per name: a second registry of this run calls load again
        # (#687) and must not record the same disabled server twice.
        next if state_for(server[:name])

        @servers << server_state(
          server,
          connected: false,
          tool_names: [],
          error: nil,
          enabled: false)
      end
      return if active.empty?

      begin
        require("mcp")
      rescue LoadError => e
        # Every declared server is recorded as down for the same reason, so the
        # per-server report stays complete: "why is my server missing" has one
        # answer here rather than an empty list the reader must interpret.
        error = "mcp gem could not be loaded (#{e.message})"
        active.each do |server|
          @servers << server_state(server, connected: false, tool_names: [], error:)
        end
        note("mcp gem could not be loaded (#{e.message}) - no MCP tools", :warn)
        return
      end

      active.each { |server| load_server(registry, server) }
    end

    # What the session stores (issue #405): the servers THIS run connected and
    # the tool names they contributed. A failed server is not stored - the saved
    # session should describe the tool set the conversation actually had, and a
    # server that never connected contributed none.
    def connected_summary
      @servers.filter_map do |server|
        next unless server.connected

        { name: server.name, transport: server.transport, tools: server.tool_names }
      end
    end

    # Issue #405: a saved session names the MCP tools its conversation had. The
    # config of the resumed run may say otherwise (the example server is no
    # longer running, the entry was removed, the server now lists different
    # tools). Comparing the two is what turns a silently smaller tool set into a
    # stated fact - the same reason the startup banner exists.
    def report_saved_session(saved)
      Array(saved).each do |entry|
        entry = entry.transform_keys(&:to_sym)
        report_saved_server(entry[:name], Array(entry[:tools]))
      end
    end

    # Close every server connection this run opened, so a spawned server is not
    # left running after the CLI exits. The pools own the connections, so close
    # closes each pool's connections (every size) - the close-once rule unchanged.
    def close
      @pools.each_value do |pool|
        pool.connections.each(&:close)
      end
      @pools = {}
    end

    # A collision note is per TOOL, not per server, so /mcp reports it apart from
    # the server list. It is selected here rather than by a caller matching the
    # text: this class is what writes that note.
    def collision_notes
      @status_notes.select { |text| text.include?("collides with a built-in tool") }
    end

    private

    # One server for ONE registry: a server this run already reached (#687)
    # registers from its stored tools/list answer instead of connecting twice;
    # a server that never connected stays failed, not retried per job.
    def load_server(registry, server)
      state = state_for(server[:name])
      return connect_server(registry, server) if state.nil?

      register_adapters(registry, state) if state.connected
    end

    def state_for(name)
      @servers.find { |server| server.name == name }
    end

    def register_adapters(registry, state)
      register_tools(
        registry,
        state.name,
        @pools[state.name],
        Array(@tool_sets[state.name]),
        announcing: false)
    end

    def report_saved_server(name, saved_tools)
      state = @servers.find { |server| server.name == name }
      label = "#{name} (#{saved_tools.size} tool(s) in the saved session)"

      if state.nil?
        note("MCP server #{label} is not declared in this run's config", :warn)
        return
      end
      # Disabled is not a failure to reach: the server was never tried, so saying
      # "could not reach" would send the user to debug something that is off on
      # purpose.
      unless state.enabled
        note("MCP server #{label} is disabled in this run's config", :warn)
        return
      end
      unless state.connected
        note("MCP server #{label} is declared but this run could not reach it", :warn)
        return
      end

      missing = saved_tools - state.tool_names
      return if missing.empty?

      note(
        "MCP server #{name} answered with #{state.tool_names.size} tool(s); " \
          "#{missing.size} from the saved session are missing: #{missing.join(', ')}",
        :warn)
    end

    # One server: open its transport + handshake + tools/list, then register
    # each tool. A connect failure closes the (possibly half-open) connection
    # and records a note; the run continues without that server's tools. The
    # outcome is recorded as a ServerState either way - /mcp must be able to say
    # a declared server is DOWN, not only that something went wrong once at
    # startup.
    def connect_server(registry, server)
      connection = ServerConnection.new(
        name: server[:name],
        command: server[:command],
        args: server[:args],
        env: server[:env],
        url: server[:url],
        headers: server[:headers])
      # LoadError beside StandardError: a lazy mcp gem dependency raises it.
      begin
        mcp_tools = connection.connect
      rescue StandardError, LoadError => e
        connection.close
        error = ErrorText.label(e)
        @servers << server_state(server, connected: false, tool_names: [], error:)
        note("MCP server '#{server[:name]}' failed to start (#{error})", :warn)
        return
      end
      # One size-1 pool per connected server (issue #548). The pool owns the
      # connection and hands it out one borrower at a time. Building N connections
      # to one server (a size > 1 pool) is the later capacity knob; today it is 1.
      pool = ConnectionPool.new([connection])
      @pools[server[:name]] = pool
      @tool_sets[server[:name]] = mcp_tools

      registered_names = register_tools(
        registry, server[:name], pool, mcp_tools, announcing: true)
      @servers << server_state(
        server,
        connected: true,
        tool_names: registered_names,
        error: nil)
      note(
        "MCP server '#{server[:name]}' connected: #{registered_names.size} tool(s)",
        :info)
    end

    # Register one server's tools into ONE registry, answering the names that
    # landed. `announcing` is true only for the build that CONNECTED: a later
    # registry must not repeat a collision note (#687).
    def register_tools(registry, name, pool, mcp_tools, announcing:)
      registered = []
      mcp_tools.each do |mcp_tool|
        adapter = ToolAdapter.new(server_name: name, mcp_tool:, pool:, logger: @logger)
        if registry.get(adapter.name)
          note(
            "skipped MCP tool '#{adapter.name}' " \
              "(name collides with a built-in tool)",
            :warn) if announcing
          next
        end
        registry.register(adapter)
        registered << adapter.name
      end
      registered
    end

    def server_state(server, connected:, tool_names:, error:, enabled: true)
      ServerState.new(
        name: server[:name],
        transport: server[:url] ? "http" : "stdio",
        target: server[:url] || [server[:command], *Array(server[:args])].join(" "),
        connected:,
        tool_names:,
        error:,
        enabled:)
    end

    # Every note is BOTH a banner line (status_notes) and a log line, so a
    # server that failed to load leaves a trace even when the banner is quiet.
    def note(text, level)
      @status_notes << text
      logger.public_send(level, text)
    end
  end
end
