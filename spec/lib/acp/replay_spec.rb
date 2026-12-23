# frozen_string_literal: true

require "spec_helper"
require "acp/replay"

RSpec.describe Acp::Replay do
  # The chain Replay reads is a list of Chain::Message entries (#803): a fixture
  # says what an entry IS, not which keys it happens to hold.
  def entry(**fields)
    Chain::Message.from_h(fields)
  end

  def replay(messages)
    described_class.new(messages).updates
  end

  def text_of(update)
    update.dig(:content, :text)
  end

  it "replays a user message as a user_message_chunk" do
    updates = replay([entry(role: "user", content: "hi")])

    expect(updates).to eq([{
      sessionUpdate: "user_message_chunk",
      content: { type: "text", text: "hi" }
    }])
  end

  it "skips the system message and an empty text" do
    updates = replay([
      entry(role: "system", content: "rules"),
      entry(role: "user", content: ""),
      entry(role: "assistant", content: nil),
      entry(role: "user", content: "hi")
    ])

    expect(updates.size).to eq(1)
    expect(text_of(updates.first)).to eq("hi")
  end

  it "replays an assistant message as its reasoning then its text" do
    updates = replay([entry(role: "assistant", reasoning: "think", content: "answer")])

    expect(updates.map { |u| u[:sessionUpdate] })
      .to eq(["agent_thought_chunk", "agent_message_chunk"])
    expect(updates.map { |u| text_of(u) }).to eq(["think", "answer"])
  end

  it "opens a tool call in progress and closes it on the tool message" do
    updates = replay([
      entry(role: "assistant",
            tool_calls: [{ id: "c1", function: { name: "file.read", arguments: "{}" } }]),
      entry(role: "tool", tool_call_id: "c1", content: "the file")
    ])

    expect(updates).to eq([
      { sessionUpdate: "tool_call", toolCallId: "tool-call-1", title: "file.read",
        name: "file.read", kind: "read", status: "in_progress" },
      { sessionUpdate: "tool_call_update", toolCallId: "tool-call-1",
        status: "completed" }
    ])
  end

  it "closes a call whose tool message never arrived" do
    updates = replay([
      entry(role: "assistant",
            tool_calls: [{ id: "c1", function: { name: "run.command" } }])
    ])

    expect(updates.last).to eq(
      sessionUpdate: "tool_call_update", toolCallId: "tool-call-1",
      status: "completed")
  end

  it "forwards no tool input and no tool output" do
    updates = replay([
      entry(role: "assistant",
            tool_calls: [{ id: "c1", function: { name: "file.read",
                                                 arguments: "{\"path\":\"/etc/shadow\"}" } }]),
      entry(role: "tool", tool_call_id: "c1", content: "secret")
    ])

    expect(JSON.generate(updates)).not_to include("/etc/shadow", "secret")
  end

  it "breaks consecutive chunks of one kind so they do not run together" do
    updates = replay([
      entry(role: "user", content: "one"),
      entry(role: "user", content: "two")
    ])

    expect(text_of(updates.first)).to eq("one")
    expect(text_of(updates.last)).to eq("\n\ntwo")
  end

  it "ignores anything that is not an entry, and a system message" do
    expect(replay([nil, "text", entry(role: "system", content: "x")])).to eq([])
  end
end