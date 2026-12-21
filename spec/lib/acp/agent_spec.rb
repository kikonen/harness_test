# frozen_string_literal: true

require "spec_helper"
require "acp/agent"

RSpec.describe Acp::Agent do
  subject(:agent) { described_class.new }

  describe "initialize" do
    it "negotiates v1 and advertises its capabilities" do
      result = agent.call("initialize", { "protocolVersion" => 1 })

      expect(result[:protocolVersion]).to eq(1)
      expect(result[:agentCapabilities]).to eq(
        loadSession: false,
        promptCapabilities: { image: false, embeddedContext: false },
        mcpCapabilities: { http: true, sse: true }
      )
      expect(result[:agentInfo][:name]).to eq("harness")
      expect(result[:authMethods]).to eq([])
    end
  end

  describe "session/new" do
    it "returns a session id for an existing cwd" do
      result = agent.call("session/new", { "cwd" => Dir.pwd })

      expect(result[:sessionId]).to match(%r{\A[0-9a-f-]{36}\z})
    end

    it "falls back to the process cwd for a missing or nonexistent cwd" do
      expect(agent.call("session/new", {})[:sessionId])
        .to match(%r{\A[0-9a-f-]{36}\z})
      expect(agent.call("session/new", { "cwd" => "/no/such/dir" })[:sessionId])
        .to match(%r{\A[0-9a-f-]{36}\z})
    end

    it "normalizes the client's mcpServers and hands them to the bridge" do
      bridge = double("bridge")
      bridged = described_class.new(bridge:)
      session_id = bridged.call("session/new", {
        "cwd" => Dir.pwd,
        "mcpServers" => [{ "name" => "fs", "command" => "/bin/mcp-fs",
                          "env" => [{ "name" => "K", "value" => "v" }] }]
      })[:sessionId]
      allow(bridge).to receive(:prompt)
        .with(session_id:, cwd: Dir.pwd,
              mcp_servers: [{ name: "fs", command: "/bin/mcp-fs",
                              args: [], env: { "K" => "v" } }],
              blocks: [{ "type" => "text", "text" => "hi" }])
        .and_return("end_turn")

      result = bridged.call("session/prompt", {
        "sessionId" => session_id,
        "prompt" => [{ "type" => "text", "text" => "hi" }]
      })

      expect(result).to eq(stopReason: "end_turn")
    end

    it "warns and skips a malformed mcpServer entry" do
      logger = double("logger", warn: nil)
      warned = described_class.new(logger:)
      warned.call("session/new", {
        "cwd" => Dir.pwd, "mcpServers" => [{ "command" => "/bin/x" }]
      })

      expect(logger).to have_received(:warn).with(/needs a name/)
    end
  end

  describe "session/prompt" do
    let(:bridge) { double("bridge") }
    let(:notes)  { [] }
    let(:notified) { described_class.new(bridge:, notify: ->(m, p) { notes << [m, p] }) }

    def new_session
      agent_session = notified.call("session/new", { "cwd" => Dir.pwd })
      agent_session[:sessionId]
    end

    it "runs the bridge and answers with its stop reason" do
      session_id = new_session
      allow(bridge).to receive(:prompt)
        .with(session_id:, cwd: Dir.pwd, mcp_servers: [],
              blocks: [{ "type" => "text", "text" => "hi" }])
        .and_return("end_turn")

      result = notified.call("session/prompt", {
        "sessionId" => session_id,
        "prompt" => [{ "type" => "text", "text" => "hi" }]
      })

      expect(result).to eq(stopReason: "end_turn")
    end

    it "routes the bridge's emit block to session/update notifications" do
      session_id = new_session
      update = { sessionUpdate: "agent_message_chunk",
                 content: { type: "text", text: "hello" } }
      allow(bridge).to receive(:prompt) do |**_kwargs, &emit|
        emit.call(update)
        "end_turn"
      end

      notified.call("session/prompt", {
        "sessionId" => session_id, "prompt" => []
      })

      expect(notes).to eq([["session/update", { sessionId: session_id, update: }]])
    end

    it "rejects an unknown session and a non-array prompt" do
      expect { notified.call("session/prompt", { "sessionId" => "x", "prompt" => [] }) }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INVALID_PARAMS) }
      session_id = new_session
      expect { notified.call("session/prompt", { "sessionId" => session_id }) }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INVALID_PARAMS) }
    end

    it "reports internal error when no bridge is wired" do
      session_id = agent.call("session/new", { "cwd" => Dir.pwd })[:sessionId]

      expect { agent.call("session/prompt", { "sessionId" => session_id, "prompt" => [] }) }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INTERNAL_ERROR) }
    end
  end

  describe "session/cancel" do
    it "cancels a known session through the bridge" do
      bridge = double("bridge")
      bridged = described_class.new(bridge:)
      session_id = bridged.call("session/new", { "cwd" => Dir.pwd })[:sessionId]
      expect(bridge).to receive(:cancel).with(session_id)

      expect(bridged.call("session/cancel", { "sessionId" => session_id })).to eq({})
    end

    it "rejects an unknown session" do
      expect { agent.call("session/cancel", { "sessionId" => "x" }) }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INVALID_PARAMS) }
    end
  end

  it "answers an unknown method with method not found" do
    expect { agent.call("session/load", {}) }
      .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::METHOD_NOT_FOUND) }
  end
end