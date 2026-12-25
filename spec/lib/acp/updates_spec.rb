# frozen_string_literal: true

require "spec_helper"
require "acp/updates"

RSpec.describe Acp::Updates do
  subject(:updates) { described_class.new }

  def start_event(name: "file.read", call_id: "call-1")
    { job: 7, type: :tool_call, origin: name,
      content: { phase: :start, call_id:, name: } }
  end

  def end_event(succeeded: true, text: "42 lines", call_id: "call-1")
    { job: 7, type: :tool_call, origin: "file.read",
      content: { phase: :end, call_id:, name: "file.read", succeeded:, text: } }
  end

  describe "tool activity" do
    it "reports a call as in_progress while it runs" do
      expect(updates.feed(start_event)).to eq([{
        sessionUpdate: "tool_call",
        toolCallId: "tool-call-1",
        title: "file.read",
        name: "file.read",
        kind: "read",
        status: "in_progress"
      }])
    end

    it "closes the call with the result the tool returned" do
      updates.feed(start_event)

      expect(updates.feed(end_event)).to eq([{
        sessionUpdate: "tool_call_update",
        toolCallId: "tool-call-1",
        status: "completed",
        content: [{ type: "content", content: { type: "text", text: "42 lines" } }]
      }])
    end

    it "marks a tool that raised as failed" do
      updates.feed(start_event)

      failed = updates.feed(end_event(succeeded: false, text: "Err::Boom")).first

      expect(failed[:status]).to eq("failed")
    end

    it "carries no content for a call that reported no text" do
      updates.feed(start_event)

      expect(updates.feed(end_event(text: nil))).to eq([{
        sessionUpdate: "tool_call_update",
        toolCallId: "tool-call-1",
        status: "completed"
      }])
    end

    it "ignores an end whose call it never saw" do
      expect(updates.feed(end_event)).to eq([])
    end

    it "closes a call the turn left open, before the answer" do
      updates.feed(start_event)

      expect(updates.finish("done").map { |u| u[:sessionUpdate] })
        .to eq(%w[tool_call_update agent_message_chunk])
    end

    it "closes a call the turn left open on a cancelled turn as failed" do
      updates.feed(start_event)

      closed = updates.finish("partial", cancelled: true).first

      expect(closed[:status]).to eq("failed")
    end

    it "names the kind from the tool, defaulting to other" do
      expect(updates.feed(start_event(name: "shell.run")).first[:kind])
        .to eq("execute")
      expect(updates.feed(start_event(name: "no.such")).first[:kind])
        .to eq("other")
    end
  end

  describe "the turn's text" do
    it "streams a round's text as a message chunk" do
      expect(updates.feed({ type: :response, content: "first" })).to eq([{
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "first" }
      }])
    end

    it "separates the rounds so their text does not run together" do
      updates.feed({ type: :response, content: "first" })

      second = updates.feed({ type: :response, content: "second" }).first

      expect(second[:content][:text]).to eq("\n\nsecond")
    end

    it "reports a round's reasoning as a thought chunk" do
      expect(updates.feed({ type: :plan, content: "let me look" })).to eq([{
        sessionUpdate: "agent_thought_chunk",
        content: { type: "text", text: "let me look" }
      }])
    end

    it "does not repeat the answer when the rounds already sent it" do
      updates.feed({ type: :response, content: "hi there" })

      expect(updates.finish("hi there")).to eq([])
    end

    it "sends the answer when no round sent text" do
      expect(updates.finish("the answer").map { |u| u[:sessionUpdate] })
        .to eq(["agent_message_chunk"])
    end

    it "sends nothing for an empty or unmapped event" do
      expect(updates.feed({ type: :response, content: "" })).to eq([])
      expect(updates.feed({ type: :plan, content: nil })).to eq([])
      expect(updates.feed({ type: :tool_call, content: "nonsense" })).to eq([])
      expect(updates.feed({ type: :status_ok, content: "ok" })).to eq([])
    end
  end
end