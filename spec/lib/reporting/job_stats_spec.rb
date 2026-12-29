# frozen_string_literal: true

require 'spec_helper'
require 'reporting/job_stats'

# Reporting::JobStats (#588): the engine stats surface is stateless over its
# owner - every verb routes LIVE to TurnStats / RequestLog / ContextLines - so
# these specs drive the class with a stand-in owner and assert the routing and
# the report shape; the collaborators' own arithmetic stays their specs'.
RSpec.describe Reporting::JobStats do
  let(:turn_stats) { double("turn_stats") }
  let(:request_log) { double("request_log") }
  # The indicator is appended to every report line: nil is the quiet default.
  let(:context_lines) { double("context_lines", indicator: nil) }
  let(:session_manager) { double("session_manager", job_id: 7) }
  let(:owner) do
    double("owner", turn_stats:, request_log:, context_lines:, session_manager:,
                    compact_trigger_tokens: 80_000)
  end

  let(:stats) { described_class.new(owner) }

  # A committed turn's snapshot as TurnStats publishes it: no pending
  # iteration, so the full token/performance report applies.
  def turn_stats_payload(overrides = {})
    {
      elapsed_seconds: 12.0,
      usage: { prompt_tokens: 100, completion_tokens: 20, total_tokens: 120 },
      performance: nil,
      iterations: 2,
      pending_iteration: nil
    }.merge(overrides)
  end

  describe 'aborted_turn_stats_line' do
    it 'reports the answered-over-sent iterations of the job that ran' do
      allow(turn_stats).to receive(:aborted).with(7).and_return(
        job_id: 7, elapsed_seconds: 3.0, iterations: 1, pending_iteration: 2)

      line = stats.aborted_turn_stats_line(7)

      expect(line[:label]).to eq("turn")
      expect(line[:message]).to include("🔄 1 of 2 iterations answered")
      # An aborted turn reports NO token or performance figures.
      expect(line[:message]).not_to include("tokens")
    end

    it 'is nil for a snapshot another job wrote' do
      allow(turn_stats).to receive(:aborted).with(7).and_return(job_id: 8)

      expect(stats.aborted_turn_stats_line(7)).to be_nil
    end

    it 'is nil when the turn reported nothing' do
      allow(turn_stats).to receive(:aborted).with(7).and_return(nil)

      expect(stats.aborted_turn_stats_line(7)).to be_nil
    end
  end

  describe 'emit_stats' do
    it 'emits the rendered report as a :stats event' do
      allow(Worker).to receive(:emit)

      stats.emit_stats(turn_stats_payload)

      # The event carries the report as DATA ({ label:, message: }), never a
      # pre-rendered string: painting it is the sink's job (issue #146).
      expect(Worker).to have_received(:emit).with(
        :stats, origin: :turn_engine,
        content: a_hash_including(
          label: "turn",
          message: a_string_including("🔄 2 iterations", "100→20 tokens (120 total)")))
    end

    it 'emits nothing for a nil payload' do
      allow(Worker).to receive(:emit)

      stats.emit_stats(nil)

      expect(Worker).not_to have_received(:emit)
    end
  end

  describe 'format_elapsed' do
    it 'reads sub-minute seconds and minute-and-over alike' do
      expect(stats.format_elapsed(12.5)).to eq("12.5s")
      expect(stats.format_elapsed(125.5)).to eq("2m 05,50s")
    end
  end

  it 'appends the context indicator to the report' do
    allow(context_lines).to receive(:indicator).and_return("ctx 42%")

    line = stats.stats_line(turn_stats_payload)

    expect(line[:message]).to end_with(" | ctx 42%")
  end

  it 'wires the spinner rate lambda through the request log to the live rate' do
    rate_lambda = nil
    allow(request_log).to receive(:wait_line) { |rate| rate_lambda = rate }
    allow(turn_stats).to receive(:rate_segment).and_return("12 tok/s")

    stats.request_wait_suffix.call

    expect(rate_lambda.call(pad: true)).to eq("12 tok/s")
    expect(turn_stats).to have_received(:rate_segment).with(pad: true)
  end

  it 'routes the tool wait line through the request log' do
    allow(request_log).to receive(:tool_wait_line).and_return("waiting on a tool")

    expect(stats.tool_wait_suffix.call).to eq("waiting on a tool")
  end

  it 'routes the rate verbs to TurnStats' do
    allow(turn_stats).to receive(:rate_segment).and_return("seg")
    allow(turn_stats).to receive(:record_rate)
    allow(turn_stats).to receive(:forget_rate)

    expect(stats.last_rate_segment(pad: true)).to eq("seg")
    stats.record_last_rate({ prompt_tokens: 5 }, 2.0)
    stats.forget_last_rate

    expect(turn_stats).to have_received(:record_rate).with({ prompt_tokens: 5 }, 2.0)
    expect(turn_stats).to have_received(:forget_rate)
  end

  it 'routes the context verbs through ContextLines' do
    allow(context_lines).to receive(:live).and_return("live ctx")
    allow(context_lines).to receive(:usage).and_return("usage ctx")

    expect(stats.context_indicator).to be_nil
    expect(stats.context_indicator_live).to eq("live ctx")
    expect(stats.context_indicator_live([1, 2])).to eq("live ctx")
    expect(stats.context_usage).to eq("usage ctx")
    expect(context_lines).to have_received(:usage).with(80_000)
  end
end