# frozen_string_literal: true

require "spec_helper"
require "json"
require "stringio"
require "acp/connection"
require "acp/agent"

RSpec.describe Acp::Connection do
  let(:output) { StringIO.new }
  let(:agent)  { Acp::Agent.new }
  let(:input)  { StringIO.new }
  subject(:connection) { described_class.new(input:, output:, agent:) }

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

  it "answers a message without a method string as invalid request" do
    send_lines(jsonrpc: "2.0", id: 3, params: {})
    connection.run

    expect(messages.first["error"]["code"]).to eq(-32_600)
    expect(messages.first["id"]).to eq(3)
  end

  it "answers an unknown method with method not found" do
    send_lines(jsonrpc: "2.0", id: 4, method: "session/load", params: {})
    connection.run

    expect(messages.first["error"]["code"]).to eq(-32_601)
  end

  it "renders an Acp::Error with its code, message and data" do
    failing = double("agent")
    allow(failing).to receive(:call)
      .and_raise(Acp::Error.new(Acp::INVALID_PARAMS, "bad params", "k" => 1))
    conn = described_class.new(input:, output:, agent: failing)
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
    conn = described_class.new(input:, output:, agent: failing)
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
    conn = described_class.new(input:, output:, agent: slow)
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
end