# frozen_string_literal: true

require "spec_helper"
require "logger"
require "acp/agent"

RSpec.describe Acp::Agent do
  let(:logger) { Logger.new(File::NULL) }
  let(:bridge) { config_bridge }
  let(:notify) { ->(*) {} }

  subject(:agent) { described_class.new(bridge:, notify:, logger:) }

  # The full bridge surface the Agent reaches for: sessions open on it,
  # option lists read back and set through it, capabilities and cancels
  # recorded on it. Examples that assert on an option call re-stub it.
  def config_bridge(options: [])
    d = double("bridge")
    allow(d).to receive(:open_session)
    allow(d).to receive(:load_session)
    allow(d).to receive(:config_options).and_return(options)
    allow(d).to receive(:set_config_option).and_return([])
    allow(d).to receive(:elicitation_form_supported=)
    allow(d).to receive(:cancel)
    d
  end

  describe "initialize" do
    it "negotiates v1 and advertises its capabilities" do
      result = agent.call("initialize", { "protocolVersion" => 1 })

      expect(result[:protocolVersion]).to eq(1)
      expect(result[:agentCapabilities]).to eq(
        loadSession: true,
        promptCapabilities: { image: false, embeddedContext: false },
        sessionCapabilities: { options: {} },
        mcpCapabilities: { http: true, sse: true }
      )
      expect(result[:agentInfo][:name]).to eq("harness")
      expect(result[:authMethods]).to eq([])
    end

    it "records whether the client advertised form-mode elicitation" do
      bridge = double("bridge")
      allow(bridge).to receive(:elicitation_form_supported=)
      bridged = described_class.new(bridge:, notify:, logger:)
      params = { "protocolVersion" => 1,
                 "clientCapabilities" => { "elicitation" => { "form" => {} } } }

      bridged.call("initialize", params)

      expect(bridge).to have_received(:elicitation_form_supported=).with(true)
    end

    it "records no form when the client does not advertise it" do
      bridge = double("bridge")
      allow(bridge).to receive(:elicitation_form_supported=)
      bridged = described_class.new(bridge:, notify:, logger:)

      bridged.call("initialize", { "protocolVersion" => 1 })

      expect(bridge).to have_received(:elicitation_form_supported=).with(false)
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
      bridge = config_bridge
      bridged = described_class.new(bridge:, notify:, logger:)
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

    it "opens the session on the bridge with its cwd and servers" do
      bridge = config_bridge
      opened = []
      allow(bridge).to receive(:open_session) do |sid, cwd, servers|
        opened << [sid, cwd, servers]
      end
      bridged = described_class.new(bridge:, notify:, logger:)

      session_id = bridged.call("session/new", {
        "cwd" => Dir.pwd,
        "mcpServers" => [{ "name" => "fs", "command" => "/bin/mcp-fs",
                          "env" => [{ "name" => "K", "value" => "v" }] }]
      })[:sessionId]

      expect(opened).to eq([[session_id, Dir.pwd,
                             [{ name: "fs", command: "/bin/mcp-fs",
                                args: [], env: { "K" => "v" } }]]])
    end

    it "warns and skips a malformed mcpServer entry" do
      logger = double("logger", warn: nil)
      warned = described_class.new(bridge:, notify:, logger:)
      warned.call("session/new", {
        "cwd" => Dir.pwd, "mcpServers" => [{ "command" => "/bin/x" }]
      })

      expect(logger).to have_received(:warn).with(/needs a name/)
    end

    it "includes the bridge's config options when there are any" do
      option = { id: "model", name: "Model", type: "select",
                 currentValue: "fast", options: [] }
      bridge = config_bridge(options: [option])

      result = described_class.new(bridge:, notify:, logger:).call(
        "session/new", { "cwd" => Dir.pwd })

      expect(result[:configOptions]).to eq([option])
    end

    it "omits configOptions when the bridge offers none" do
      result = described_class.new(bridge:, notify:, logger:)
        .call("session/new", { "cwd" => Dir.pwd })

      expect(result).not_to have_key(:configOptions)
    end

    it "applies initial configOptions in order, as set_config_option calls" do
      bridge = config_bridge
      applied = []
      allow(bridge).to receive(:set_config_option) do |sid, config_id, value|
        applied << [sid, config_id, value]
        []
      end
      bridged = described_class.new(bridge:, notify:, logger:)

      session_id = bridged.call("session/new", {
        "cwd" => Dir.pwd,
        "configOptions" => [{ "configId" => "model", "value" => "strong" }]
      })[:sessionId]

      expect(applied).to eq([[session_id, "model", "strong"]])
    end

    it "ignores an initial entry the bridge cannot apply" do
      logger = double("logger", warn: nil)
      bridge = config_bridge
      allow(bridge).to receive(:set_config_option)
        .and_raise(Acp::Error.new(Acp::INVALID_PARAMS, "no such model profile"))
      bridged = described_class.new(bridge:, notify:, logger:)

      result = bridged.call("session/new", {
        "cwd" => Dir.pwd,
        "configOptions" => [{ "configId" => "model", "value" => "nope" }]
      })

      expect(result[:sessionId]).to match(%r{\A[0-9a-f-]{36}\z})
      expect(logger).to have_received(:warn)
        .with(/ignoring initial config option "model"/)
    end

    it "rejects configOptions that break the schema" do
      malformed = [
        "not-an-array",
        [{ "value" => "fast" }],
        [{ "configId" => "model", "value" => 7 }],
        [{ "configId" => "model", "value" => true }],
        [{ "configId" => "model", "value" => "a" },
         { "configId" => "model", "value" => "b" }]
      ]

      malformed.each do |entries|
        expect { agent.call("session/new", { "cwd" => Dir.pwd, "configOptions" => entries }) }
          .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INVALID_PARAMS) }
      end
    end

    it "accepts a boolean-typed entry at schema level" do
      result = agent.call("session/new", {
        "cwd" => Dir.pwd,
        "configOptions" => [{ "configId" => "brave", "type" => "boolean",
                              "value" => true }]
      })

      expect(result[:sessionId]).to match(%r{\A[0-9a-f-]{36}\z})
    end
  end

  describe "session/options" do
    it "answers what a new session would start with" do
      option = { id: "model", currentValue: "fast" }
      bridge = config_bridge
      allow(bridge).to receive(:config_options).with(nil).and_return([option])
      bridged = described_class.new(bridge:, notify:, logger:)

      result = bridged.call("session/options", { "cwd" => Dir.pwd })

      expect(result).to eq(configOptions: [option])
    end

    it "answers what an existing session carries" do
      option = { id: "model", currentValue: "strong" }
      bridge = config_bridge
      bridged = described_class.new(bridge:, notify:, logger:)
      session_id = bridged.call("session/new", { "cwd" => Dir.pwd })[:sessionId]
      allow(bridge).to receive(:config_options)
        .with(session_id).and_return([option])

      result = bridged.call("session/options", { "sessionId" => session_id })

      expect(result).to eq(configOptions: [option])
    end

    it "rejects a sessionId the agent does not have" do
      expect { agent.call("session/options", { "sessionId" => "x" }) }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::RESOURCE_NOT_FOUND) }
    end

  end

  describe "session/set_config_option" do
    it "applies the option and answers with the full list" do
      bridge = config_bridge
      option = { id: "model", currentValue: "strong" }
      bridged = described_class.new(bridge:, notify:, logger:)
      session_id = bridged.call("session/new", { "cwd" => Dir.pwd })[:sessionId]
      allow(bridge).to receive(:set_config_option)
        .with(session_id, "model", "strong")
        .and_return([option])

      result = bridged.call("session/set_config_option", {
        "sessionId" => session_id, "configId" => "model", "value" => "strong"
      })

      expect(result).to eq(configOptions: [option])
    end

    it "rejects an unknown session" do
      expect do
        described_class.new(bridge:, notify:, logger:)
          .call("session/set_config_option",
                { "sessionId" => "x", "configId" => "model", "value" => "fast" })
      end.to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INVALID_PARAMS) }
    end

  end

  describe "session/prompt" do
    let(:notes)  { [] }
    let(:notified) do
      described_class.new(bridge:, notify: ->(m, p) { notes << [m, p] }, logger:)
    end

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

  end

  describe "session/cancel" do
    it "cancels a known session through the bridge" do
      bridge = config_bridge
      bridged = described_class.new(bridge:, notify:, logger:)
      session_id = bridged.call("session/new", { "cwd" => Dir.pwd })[:sessionId]
      expect(bridge).to receive(:cancel).with(session_id)

      expect(bridged.call("session/cancel", { "sessionId" => session_id })).to eq({})
    end

    it "rejects an unknown session" do
      expect { agent.call("session/cancel", { "sessionId" => "x" }) }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INVALID_PARAMS) }
    end
  end

  describe "session/load" do
    it "restores the session and answers with the options it carries" do
      bridged = described_class.new(bridge:, notify:, logger:)
      expect(bridge).to receive(:load_session)
        .with("s1", Dir.pwd, [])

      result = bridged.call("session/load", { "sessionId" => "s1" })

      expect(result).to eq({})
    end

    it "replays through session/update notifications as it restores" do
      notes = []
      bridged = described_class.new(
        bridge:, notify: ->(m, p) { notes << [m, p] }, logger:)
      allow(bridge).to receive(:load_session) do |_id, _cwd, _servers, &emit|
        emit.call({ sessionUpdate: "user_message_chunk" })
      end

      bridged.call("session/load", { "sessionId" => "s1" })

      expect(notes).to eq([["session/update", {
        sessionId: "s1", update: { sessionUpdate: "user_message_chunk" }
      }]])
    end

    it "hands the bridge the cwd, the servers and the initial options" do
      bridged = described_class.new(bridge:, notify:, logger:)
      expect(bridge).to receive(:load_session)
        .with("s1", Dir.pwd,
              [{ name: "fs", command: "/bin/cat", args: [], env: {} }])
      expect(bridge).to receive(:set_config_option)
        .with("s1", "model", "strong")

      bridged.call(
        "session/load",
        { "sessionId" => "s1",
          "mcpServers" => [{ "name" => "fs", "command" => "/bin/cat" }],
          "configOptions" => [{ "configId" => "model", "value" => "strong" }] })
    end

    it "refuses a request without a sessionId" do
      expect { bridged_load({}) }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INVALID_PARAMS) }
    end

    it "passes an unknown session through as resource not found" do
      allow(bridge).to receive(:load_session)
        .and_raise(Acp::Error.new(Acp::RESOURCE_NOT_FOUND, "unknown session"))

      expect { bridged_load("sessionId" => "gone") }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::RESOURCE_NOT_FOUND) }
    end

    def bridged_load(params)
      described_class.new(bridge:, notify:, logger:)
                    .call("session/load", params)
    end
  end

  it "answers an unknown method with method not found" do
    expect { agent.call("session/nope", {}) }
      .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::METHOD_NOT_FOUND) }
  end
end