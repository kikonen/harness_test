# frozen_string_literal: true

require "spec_helper"
require "acp/bridge"

RSpec.describe Acp::Bridge do
  let(:worker) { double("worker", abort: nil, respond: nil) }
  let(:job) do
    instance_double(
      Job, id: 7, worker:, awaiting?: true
    )
  end
  let(:factory) { double("factory") }
  let(:file_list) { double("file_list", workdir: "/work") }
  let(:events) { Queue.new }
  let(:registry) do
    d = double("registry")
    allow(d).to receive(:record_user_prompt)
    allow(d).to receive(:route_input)
    allow(d).to receive(:tick) do
      events.pop(true)
    rescue ThreadError
      sleep 0.01
      nil
    end
    d
  end
  subject(:bridge) do
    described_class.new(registry:, harness_factory: factory, file_list:)
  end

  before do
    allow(factory).to receive(:add_harness_job)
      .with(kind: :main, launch: :spawn, base_file_list: file_list)
      .and_return(job)
  end

  def prompt_text
    blocks = [{ "type" => "text", "text" => "hello" }]
    bridge.prompt(session_id: "s1", cwd: "/work", blocks:) { |_update| nil }
  end

  def done_event
    { job: 7, type: :done, result: "hi there", round: :submit }
  end

  it "records the prompt on its job and routes it, then answers end_turn" do
    expect(registry).to receive(:record_user_prompt)
      .with("hello", job:)
    expect(registry).to receive(:route_input).with(7, "hello")
    events << done_event

    updates = []
    result = bridge.prompt(
      session_id: "s1", cwd: "/work",
      blocks: [{ "type" => "text", "text" => "hello" }]) do |u|
      updates << u
    end

    expect(result).to eq("end_turn")
    expect(updates).to eq([{
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text: "hi there" }
    }])
  end

  it "answers cancelled when the session was cancelled mid-turn" do

    result = nil
    turn = Thread.new do
      result = bridge.prompt(
        session_id: "s1", cwd: "/work",
        blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }
    end
    sleep 0.05
    bridge.cancel("s1")
    events << done_event
    turn.join

    expect(result).to eq("cancelled")
  end

  it "cancels through the job's worker without waiting for the turn lock" do
    # A cancel that took the turn lock would deadlock here: the prompt thread
    # holds it and waits for the done event this thread pushes AFTER cancel.
    expect(worker).to receive(:abort)

    turn = Thread.new do
      bridge.prompt(session_id: "s1", cwd: "/work",
                    blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }
    end
    sleep 0.05
    bridge.cancel("s1")
    events << done_event
    turn.join
  end

  it "declines a request that would otherwise block the worker" do
    expect(worker).to receive(:respond).with(nil)
    events << { job: 7, type: :__request__, kind: :dialog }
    events << done_event

    bridge.prompt(
      session_id: "s1", cwd: "/work",
      blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }
  end

  it "ignores events belonging to another job" do
    events << { job: 99, type: :done, result: "not mine", round: :submit }
    events << done_event

    result = bridge.prompt(
      session_id: "s1", cwd: "/work",
      blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }

    expect(result).to eq("end_turn")
  end

  it "reuses one job across the session's prompts" do
    expect(factory).to receive(:add_harness_job).once
    events << done_event
    events << done_event

    2.times do
      bridge.prompt(
        session_id: "s1", cwd: "/work",
        blocks: [{ "type" => "text", "text" => "again" }]) { |_update| nil }
    end
  end
end