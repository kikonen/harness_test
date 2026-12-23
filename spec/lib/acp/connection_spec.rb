# frozen_string_literal: true

require "spec_helper"
require "json"
require "stringio"
require "logger"
require "acp/connection"
require "acp/agent"

RSpec.describe Acp::Connection do
  let(:logger) { Logger.new(File::NULL) }
  let(:output) { StringIO.new }
  let(:bridge) do
    d = double("bridge")
    allow(d).to receive(:elicitation_form_supported=)
    d
  end
  let(:notify) { ->(*) {} }
  let(:agent)  { Acp::Agent.new(bridge:, notify:, logger:) }
  let(:input)  { StringIO.new }
  subject(:connection) { described_class.new(input:, output:, agent:, logger:) }

  def messages
    output.string.lines.map { |line| JSON.parse(line) }
  end

  def send_lines(*hashes)
    hashes.each { |h| input.puts(JSON.generate(h)) }
    # StringIO#puts leaves the pointer at the end: rewind so run() reads back.
    input.rewind
  end

  it "answers a request with the agent's result" do
    send_lines(jsonrpc: "2.0", id: 1, method: "initialize", params: {})
    connection.run

    expect(messages.size).to eq(1)
    expect(messages.first["id"]).to eq(1)
    expect(messages.first["result"]["protocolVersion"]).to eq(1)
  end

  it "echoes a string id unchanged" do
    send_lines(jsonrpc: "2.0", id: "abc", method: "initialize", params: {})
    connection.run

    expect(messages.first["id"]).to eq("abc")
  end

  it "answers an unparseable line with a parse error and a nil id" do
    input.puts("not json")
    input.rewind
    connection.run

    expect(messages.first["error"]["code"]).to eq(-32_700)
    expect(messages.first["id"]).to be_nil
  end

  it "answers a message with neither an id nor a method as invalid request" do
    send_lines(jsonrpc: "2.0", params: {})
    connection.run

    expect(messages.first["error"]["code"]).to eq(-32_600)
    expect(messages.first["id"]).to be_nil
  end

  it "drops a response no request of ours is waiting on" do
    send_lines(jsonrpc: "2.0", id: 3, result: { "outcome" => "selected" })
    connection.run

    expect(messages).to be_empty
  end

  it "answers a message with a method that is not a string as invalid request" do
    send_lines(jsonrpc: "2.0", id: 3, method: 42, params: {})
    connection.run

    expect(messages.first["error"]["code"]).to eq(-32_600)
    expect(messages.first["id"]).to eq(3)
  end

  it "answers an unknown method with method not found" do
    send_lines(jsonrpc: "2.0", id: 4, method: "session/nope", params: {})
    connection.run

    expect(messages.first["error"]["code"]).to eq(-32_601)
  end

  it "renders an Acp::Error with its code, message and data" do
    failing = double("agent")
    allow(failing).to receive(:call)
      .and_raise(Acp::Error.new(Acp::INVALID_PARAMS, "bad params", "k" => 1))
    conn = described_class.new(input:, output:, agent: failing, logger:)
    send_lines(jsonrpc: "2.0", id: 5, method: "session/new", params: {})
    conn.run

    error = messages.first["error"]
    expect(error).to eq(
      "code" => -32_602, "message" => "bad params", "data" => { "k" => 1 }
    )
  end

  it "answers an escaping handler exception as internal error" do
    failing = double("agent")
    allow(failing).to receive(:call).and_raise("boom")
    conn = described_class.new(input:, output:, agent: failing, logger:)
    send_lines(jsonrpc: "2.0", id: 6, method: "initialize", params: {})
    conn.run

    expect(messages.first["error"]["code"]).to eq(-32_603)
    expect(messages.first["error"]["message"]).to eq("internal error")
  end

  it "dispatches a notification without answering it" do
    expect(agent).to receive(:call).with("session/cancel", { "sessionId" => "s" })
    send_lines(jsonrpc: "2.0", method: "session/cancel", params: { "sessionId" => "s" })
    connection.run

    expect(messages).to be_empty
  end

  it "ignores blank lines" do
    input.puts("")
    input.puts("   ")
    input.rewind
    connection.run

    expect(messages).to be_empty
  end

  it "keeps dispatching while a handler blocks" do
    gate    = Queue.new
    started = Queue.new
    slow = double("agent")
    allow(slow).to receive(:call) do |method, _params|
      if method == "session/prompt"
        started << :prompt
        gate.pop
        { stopReason: "cancelled" }
      else
        { protocolVersion: 1 }
      end
    end
    conn = described_class.new(input:, output:, agent: slow, logger:)
    send_lines(
      { jsonrpc: "2.0", id: 1, method: "session/prompt", params: {} },
      { jsonrpc: "2.0", id: 2, method: "initialize", params: {} }
    )

    runner = Thread.new { conn.run }
    started.pop
    deadline = Time.now + 5
    until output.string.include?('"id":2')
      raise "timed out waiting for the second response" if Time.now > deadline

      sleep 0.01
    end
    gate << :go
    runner.join

    expect(messages.map { |m| m["id"] }).to contain_exactly(1, 2)
  end

  # SessionLogger stamps a line with the CALLING thread's name, so the name a
  # request's thread carries is what attributes its lines when several sessions
  # run at once. #run joins every handler before it returns, so the names are
  # all there once it does.
  describe "the thread a request runs on" do
    let(:names) { Queue.new }
    let(:spying) do
      d = double("agent")
      allow(d).to receive(:call) do |_method, _params|
        names << Thread.current.name
        { protocolVersion: 1 }
      end
      d
    end
    let(:conn) { described_class.new(input:, output:, agent: spying, logger:) }

    def collected(queue)
      seen = []
      seen << queue.pop until queue.empty?
      seen
    end

    it "names it after the session the request carries" do
      send_lines(
        { jsonrpc: "2.0", id: 1, method: "session/prompt",
          params: { "sessionId" => "s1" } },
        { jsonrpc: "2.0", method: "session/cancel",
          params: { "sessionId" => "s2" } }
      )
      conn.run

      expect(collected(names)).to contain_exactly("acp-s1", "acp-s2")
    end

    it "falls back to the bare prefix when the request names no session" do
      send_lines(jsonrpc: "2.0", id: 1, method: "initialize", params: {})
      conn.run

      expect(collected(names)).to eq(["acp"])
    end
  end

  # The agent asking the CLIENT: a real pipe, because our request can only be
  # answered once it is on the wire, and a StringIO is read to EOF at once.
  describe "the agent's own requests" do
    let(:pipes) { IO.pipe }
    let(:client_side) { pipes.last }
    let(:conn) { described_class.new(input: pipes.first, output:, agent:, logger:) }

    after { pipes.each { |io| io.close unless io.closed? } }

    def on_wire
      deadline = Time.now + 5
      loop do
        found = messages.find { |m| m["method"] == "session/request_permission" }
        return found if found
        raise "timed out waiting for the agent's request" if Time.now > deadline

        sleep 0.01
      end
    end

    def say(hash)
      client_side.puts(JSON.generate(hash))
      client_side.flush
    end

    # The asking side with its outcome captured: a request that RAISES must not
    # leave the spec's queue empty and the example hanging on it.
    def asking
      asked = Queue.new
      Thread.new do
        params = { "sessionId" => "s" }
        asked << [:answered, conn.request("session/request_permission", params)]
      rescue StandardError => e
        asked << [:failed, e]
      end
      asked
    end

    it "sends its request and returns the client's answer" do
      asked = asking
      sent = on_wire
      expect(sent["params"]).to eq({ "sessionId" => "s" })
      expect(sent["id"]).to be_a(Integer)

      say(jsonrpc: "2.0", id: sent["id"],
          result: { "outcome" => { "outcome" => "selected", "optionId" => "option-0" } })
      client_side.close
      conn.run

      kind, answer = asked.pop
      expect(kind).to eq(:answered)
      expect(answer).to eq({ "outcome" => { "outcome" => "selected",
                                            "optionId" => "option-0" } })
    end

    it "raises when the client answers with an error" do
      asked = asking
      sent = on_wire
      say(jsonrpc: "2.0", id: sent["id"],
          error: { "code" => -32_601, "message" => "method not found" })
      client_side.close
      conn.run

      kind, error = asked.pop
      expect(kind).to eq(:failed)
      expect(error.code).to eq(-32_601)
      expect(error.message).to eq("method not found")
    end

    it "fails a request still outstanding when the connection ends" do
      asked = asking
      on_wire
      client_side.close
      conn.run

      kind, error = asked.pop
      expect(kind).to eq(:failed)
      expect(error.message).to eq("the connection ended")
    end
  end
end