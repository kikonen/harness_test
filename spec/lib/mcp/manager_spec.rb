# frozen_string_literal: true

require 'spec_helper'
require 'mcp/manager'

RSpec.describe Mcp::Manager do
  def fake_tool(name, description = 'd', schema = {})
    Struct.new(:name, :description, :input_schema).new(name, description, schema)
  end

  def fake_connection(tools)
    conn = instance_double('Mcp::ServerConnection')
    allow(conn).to receive(:connect).and_return(tools)
    allow(conn).to receive(:close)
    conn
  end

  def failing_connection(error)
    conn = instance_double('Mcp::ServerConnection')
    allow(conn).to receive(:connect).and_raise(error)
    allow(conn).to receive(:close)
    conn
  end

  def server_entry(name: 'fs', command: 'ruby')
    { name: name, id: name, command: command, args: [], env: {} }
  end

  def http_server_entry(name: 'remote')
    { name: name, id: name, url: 'https://example.com/mcp', headers: {} }
  end

  def build_manager(logger = instance_double('Logger'))
    allow(logger).to receive(:warn)
    allow(logger).to receive(:info)
    described_class.new(logger: logger)
  end

  describe '#load' do
    it 'runs no MCP code path when no servers are configured' do
      allow(Mcp::ServerConnection).to receive(:new)
      manager = build_manager

      manager.load(ToolRegistry.new, [])

      expect(manager.status_notes).to eq([])
      expect(Mcp::ServerConnection).not_to have_received(:new)
    end

    # The flag's whole point: the entry stays in the config with its args/env, but
    # nothing is spawned or connected for it.
    it 'never reaches a server the config disabled' do
      allow(Mcp::ServerConnection).to receive(:new)
      manager = build_manager
      off = server_entry(name: 'off').merge(enabled: false)

      manager.load(ToolRegistry.new, [off])

      expect(Mcp::ServerConnection).not_to have_received(:new)
      expect(manager.status_notes).to eq([])
    end

    it 'still records a disabled server, so /mcp can say so' do
      allow(Mcp::ServerConnection).to receive(:new)
      manager = build_manager

      manager.load(ToolRegistry.new, [server_entry(name: 'off').merge(enabled: false)])

      state = manager.servers.find { |s| s.name == 'off' }
      expect(state).not_to be_nil
      expect(state.enabled).to be false
      expect(state.connected).to be false
      # Not a failure: a disabled server did not try and fail.
      expect(state.error).to be_nil
    end

    it 'connects the enabled ones and records the disabled one beside them' do
      tools = [fake_tool('read_file')]
      allow(Mcp::ServerConnection).to receive(:new).and_return(fake_connection(tools))
      registry = ToolRegistry.new
      manager  = build_manager

      manager.load(registry, [server_entry, server_entry(name: 'off').merge(enabled: false)])

      expect(registry.get('fs.read_file')).to be_a(Mcp::ToolAdapter)
      expect(manager.servers.map { |s| [s.name, s.enabled] })
        .to contain_exactly(['fs', true], ['off', false])
    end

    it 'registers a server\'s tools under the "<server>.<tool>" namespace' do
      tools = [fake_tool('read_file', 'Read a file')]
      allow(Mcp::ServerConnection).to receive(:new).and_return(fake_connection(tools))
      registry = ToolRegistry.new
      manager  = build_manager

      manager.load(registry, [server_entry])

      expect(registry.get('fs.read_file')).to be_a(Mcp::ToolAdapter)
      expect(manager.status_notes).to include("MCP server 'fs' connected: 1 tool(s)")
    end

    it 'gives a connected server a per-server pool its tools borrow from (issue #548)' do
      tools = [fake_tool('read_file')]
      conn  = fake_connection(tools)
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)
      manager = build_manager
      manager.load(ToolRegistry.new, [server_entry])

      pool = manager.pool('fs')
      expect(pool).to be_a(Mcp::ConnectionPool)
      expect(pool.size).to eq(1)
      # The pool owns the live connection the server opened.
      expect(pool.connections).to eq([conn])
    end

    it 'passes a url entry through to the connection (issue #402)' do
      tools = [fake_tool('ping')]
      allow(Mcp::ServerConnection).to receive(:new).and_return(fake_connection(tools))
      registry = ToolRegistry.new
      manager  = build_manager

      manager.load(registry, [http_server_entry])

      expect(Mcp::ServerConnection).to have_received(:new).with(
        name: 'remote', command: nil, args: nil, env: nil,
        url: 'https://example.com/mcp', headers: {}
      )
      expect(registry.get('remote.ping')).to be_a(Mcp::ToolAdapter)
    end

    it 'skips a tool whose name collides with a built-in and reports it' do
      tools = [fake_tool('read', 'Would shadow file.read')]
      allow(Mcp::ServerConnection).to receive(:new).and_return(fake_connection(tools))
      registry = ToolRegistry.new
      registry.register(Tool.new(name: 'file.read', description: 'built-in', parameters: {}, logger: Logger.new(File::NULL)))
      manager = build_manager

      manager.load(registry, [server_entry(name: 'file')])

      expect(registry.get('file.read').description).to eq('built-in')
      expect(manager.status_notes).to include(
        "skipped MCP tool 'file.read' (name collides with a built-in tool)"
      )
    end

    it 'degrades to a status note when a server fails to start' do
      conn = instance_double('Mcp::ServerConnection')
      allow(conn).to receive(:connect).and_raise(Errno::ENOENT, 'no such server')
      allow(conn).to receive(:close)
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)
      registry = ToolRegistry.new
      manager  = build_manager

      manager.load(registry, [server_entry(name: 'down')])

      expect(conn).to have_received(:close)
      expect(manager.status_notes.first).to include("MCP server 'down' failed to start")
      expect(manager.status_notes.first).to include('Errno::ENOENT')
      expect(registry.names).not_to include(a_string_matching(/^down\./))
    end

    it 'degrades when a lazy gem dependency of the mcp gem is missing' do
      conn = instance_double('Mcp::ServerConnection')
      allow(conn).to receive(:connect).and_raise(LoadError, 'event_stream_parser')
      allow(conn).to receive(:close)
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)
      registry = ToolRegistry.new
      manager  = build_manager

      expect { manager.load(registry, [server_entry(name: 'sse')]) }
        .not_to raise_error

      expect(conn).to have_received(:close)
      expect(manager.status_notes.first).to include("MCP server 'sse' failed to start")
      expect(manager.status_notes.first).to include('LoadError')
      expect(registry.names).not_to include(a_string_matching(/^sse\./))
    end

    it 'does not build a pool for a server that failed to connect' do
      conn = instance_double('Mcp::ServerConnection')
      allow(conn).to receive(:connect).and_raise(Errno::ENOENT)
      allow(conn).to receive(:close)
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)
      manager = build_manager
      manager.load(ToolRegistry.new, [server_entry(name: 'down')])

      expect(manager.pool('down')).to be_nil
    end

    it 'logs each note it records (a failed load leaves a trace)' do
      conn = instance_double('Mcp::ServerConnection')
      allow(conn).to receive(:connect).and_raise(Errno::ENOENT, 'nope')
      allow(conn).to receive(:close)
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)
      logger  = instance_double('Logger')
      allow(logger).to receive(:warn)
      allow(logger).to receive(:info)
      manager = described_class.new(logger: logger)

      manager.load(ToolRegistry.new, [server_entry(name: 'down')])

      expect(logger).to have_received(:warn)
        .with(a_string_including("MCP server 'down' failed to start"))
    end
  end

  # Issue #405: the Manager records one ServerState per declared server so /mcp
  # can report a DOWN server, not only the ones that worked.
  describe '#servers (per-server state for /mcp)' do
    def manager_with_one_down
      allow(Mcp::ServerConnection).to receive(:new) do |**kwargs|
        kwargs[:name] == 'gone' ? failing_connection(Errno::ENOENT) : fake_connection([fake_tool('ping')])
      end
      manager = build_manager
      manager.load(ToolRegistry.new, [server_entry(name: 'up'), http_server_entry(name: 'gone')])
      manager
    end

    it 'records one entry per declared server, connected or not' do
      states = manager_with_one_down.servers

      expect(states.map(&:name)).to eq(%w[up gone])
    end

    it 'marks the transport and target the server was reached through' do
      states = manager_with_one_down.servers
      stdio = states.find { |s| s.name == 'up' }
      http  = states.find { |s| s.name == 'gone' }

      expect([stdio.transport, stdio.target]).to eq(['stdio', 'ruby'])
      expect([http.transport, http.target]).to eq(['http', 'https://example.com/mcp'])
    end

    it 'records the tools a connected server contributed and the error of a down one' do
      states = manager_with_one_down.servers
      up   = states.find { |s| s.name == 'up' }
      gone = states.find { |s| s.name == 'gone' }

      expect([up.connected, up.tool_names]).to eq([true, ['up.ping']])
      expect([gone.connected, gone.tool_names]).to eq([false, []])
      expect(gone.error).to include('Errno::ENOENT')
    end
  end

  describe '#connected_summary (what the session saves)' do
    it 'stores only the servers that connected, with their tool names' do
      allow(Mcp::ServerConnection).to receive(:new) do |**kwargs|
        kwargs[:name] == 'gone' ? failing_connection(Errno::ENOENT) : fake_connection([fake_tool('ping')])
      end
      manager = build_manager
      manager.load(ToolRegistry.new, [server_entry(name: 'up'), http_server_entry(name: 'gone')])

      expect(manager.connected_summary).to eq(
        [{ name: 'up', transport: 'stdio', tools: ['up.ping'] }]
      )
    end
  end

  describe '#collision_notes' do
    it 'selects the skipped-tool notes apart from the server notes' do
      registry = ToolRegistry.new
      registry.register(Tool.new(name: 'fs.read', description: 'built-in', parameters: {}, logger: Logger.new(File::NULL)))
      allow(Mcp::ServerConnection).to receive(:new).and_return(fake_connection([fake_tool('read')]))
      manager = build_manager
      manager.load(registry, [server_entry])

      expect(manager.collision_notes)
        .to eq(["skipped MCP tool 'fs.read' (name collides with a built-in tool)"])
    end
  end

  describe '#report_saved_session (resume-time comparison, issue #405)' do
    def saved_entry(name, tools)
      { name: name, transport: 'stdio', tools: tools }
    end

    it 'notes nothing when this run connected the same tools the session saved' do
      logger = instance_double('Logger')
      allow(logger).to receive(:warn)
      allow(logger).to receive(:info)
      allow(Mcp::ServerConnection).to receive(:new).and_return(fake_connection([fake_tool('ping')]))
      manager = described_class.new(logger: logger)
      manager.load(ToolRegistry.new, [server_entry(name: 'fs')])

      manager.report_saved_session([saved_entry('fs', ['fs.ping'])])

      expect(logger).not_to have_received(:warn)
    end

    it 'notes it when the saved server is not declared in this run' do
      logger = instance_double('Logger')
      allow(logger).to receive(:warn)
      allow(logger).to receive(:info)
      manager = described_class.new(logger: logger)
      manager.report_saved_session([saved_entry('fs', ['fs.ping'])])

      expect(logger).to have_received(:warn)
      allow(logger).to receive(:info)
        .with(a_string_including("fs (1 tool(s) in the saved session) is not declared in this run's config"))
    end

    it 'notes it when the saved server is declared but this run could not reach it' do
      logger = instance_double('Logger')
      allow(logger).to receive(:warn)
      allow(Mcp::ServerConnection).to receive(:new).and_return(failing_connection(Errno::ENOENT))
      manager = described_class.new(logger: logger)
      manager.load(ToolRegistry.new, [server_entry(name: 'fs')])

      manager.report_saved_session([saved_entry('fs', ['fs.ping'])])

      expect(logger).to have_received(:warn)
        .with(a_string_including('declared but this run could not reach it'))
    end

    it 'notes the tools a connected server no longer provides' do
      logger = instance_double('Logger')
      allow(logger).to receive(:warn)
      allow(logger).to receive(:info)
      allow(Mcp::ServerConnection).to receive(:new).and_return(fake_connection([fake_tool('ping')]))
      manager = described_class.new(logger: logger)
      manager.load(ToolRegistry.new, [server_entry(name: 'fs')])

      manager.report_saved_session([saved_entry('fs', %w[fs.ping fs.gone])])

      expect(logger).to have_received(:warn)
        .with(a_string_including('fs.gone'))
    end

    # Disabled is not a failure to reach: the server was never tried, so the
    # "could not reach" line would send the user to debug something off on purpose.
    it 'says disabled, not unreachable, for a server the config turned off' do
      logger = instance_double('Logger')
      allow(logger).to receive(:warn)
      allow(logger).to receive(:info)
      allow(Mcp::ServerConnection).to receive(:new)
      manager = described_class.new(logger: logger)
      manager.load(ToolRegistry.new, [server_entry(name: 'fs').merge(enabled: false)])

      manager.report_saved_session([saved_entry('fs', ['fs.ping'])])

      expect(logger).to have_received(:warn)
        .with(a_string_including("fs (1 tool(s) in the saved session) is disabled in this run's config"))
      expect(Mcp::ServerConnection).not_to have_received(:new)
    end
  end

  # issue #687: ONE manager per run. A second registry of the same run
  # registers the server's tools from the stored tools/list answer instead of
  # connecting it again - the connection is paid once per run, not once per job.
  describe '#load with a second registry of the same run (issue #687)' do
    it 'connects the server once and registers its tools into both registries' do
      tools = [fake_tool('ping')]
      conn  = fake_connection(tools)
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)
      manager = build_manager
      first   = ToolRegistry.new
      second  = ToolRegistry.new

      manager.load(first, [server_entry])
      manager.load(second, [server_entry])

      expect(Mcp::ServerConnection).to have_received(:new).once
      expect(first.get('fs.ping')).to be_a(Mcp::ToolAdapter)
      expect(second.get('fs.ping')).to be_a(Mcp::ToolAdapter)
      # One state entry, one connect note - the banner does not repeat per job.
      expect(manager.servers.size).to eq(1)
      expect(manager.status_notes).to eq(["MCP server 'fs' connected: 1 tool(s)"])
    end

    it 'does not retry a server that failed to start for the first registry' do
      conn = failing_connection(Errno::ENOENT)
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)
      manager = build_manager

      manager.load(ToolRegistry.new, [server_entry(name: 'down')])
      manager.load(ToolRegistry.new, [server_entry(name: 'down')])

      expect(Mcp::ServerConnection).to have_received(:new).once
      expect(manager.servers.size).to eq(1)
    end

    it 'registers a colliding tool into a later registry that has no built-in, without a repeated note' do
      tools = [fake_tool('read', 'Would shadow fs.read')]
      allow(Mcp::ServerConnection).to receive(:new).and_return(fake_connection(tools))
      first        = ToolRegistry.new
      first.register(
        Tool.new(name: 'fs.read', description: 'built-in', parameters: {},
                 logger: Logger.new(File::NULL)))
      second       = ToolRegistry.new
      manager      = build_manager

      manager.load(first, [server_entry])
      manager.load(second, [server_entry])

      # The built-in won in the FIRST registry; the second has no built-in, so
      # the tool registers there - and no collision note repeats for the run.
      expect(second.get('fs.read')).to be_a(Mcp::ToolAdapter)
      # The collision note and the connect note each appear ONCE for the run.
      expect(manager.status_notes).to eq(
        ["skipped MCP tool 'fs.read' (name collides with a built-in tool)",
         "MCP server 'fs' connected: 0 tool(s)"]
      )
    end

    it 'gives both registries\' tools the one pool of the one connection' do
      conn  = fake_connection([fake_tool('ping')])
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)
      manager = build_manager
      first   = ToolRegistry.new
      second  = ToolRegistry.new
      manager.load(first, [server_entry])
      manager.load(second, [server_entry])

      first_adapter  = first.get('fs.ping')
      second_adapter = second.get('fs.ping')
      expect(first_adapter.instance_variable_get(:@pool))
        .to be(second_adapter.instance_variable_get(:@pool))
    end
  end

  describe '#close' do
    it 'closes every connection it opened' do
      tools = [fake_tool('ping')]
      conn  = fake_connection(tools)
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)
      manager = build_manager
      manager.load(ToolRegistry.new, [server_entry])

      manager.close

      expect(conn).to have_received(:close)
    end

    it 'closes each server pool\'s connections (issue #548)' do
      conn  = fake_connection([fake_tool('ping')])
      allow(Mcp::ServerConnection).to receive(:new).and_return(conn)
      manager = build_manager
      manager.load(ToolRegistry.new, [server_entry])

      manager.close

      expect(conn).to have_received(:close)
      expect(manager.pool('fs')).to be_nil
    end

    it 'gives each server its own pool so a different server is never blocked (issue #548)' do
      allow(Mcp::ServerConnection).to receive(:new) { fake_connection([fake_tool('ping')]) }
      manager = build_manager
      manager.load(ToolRegistry.new, [server_entry(name: 'a'), http_server_entry(name: 'b')])

      expect(manager.pool('a')).not_to be(manager.pool('b'))
    end

    it 'is a no-op when nothing was loaded' do
      manager = build_manager

      expect { manager.close }.not_to raise_error
    end
  end
end
