# frozen_string_literal: true

require 'spec_helper'
require 'chain'

# An assistant turn carrying tool calls: their results are not beside it yet. The
# calls stay verbatim, so a killed mid-turn run keeps the round it made.
RSpec.describe Chain::ToolCall do
  it 'refuses a turn with no calls' do
    expect { described_class.new(content: nil, tool_calls: nil) }
      .to raise_error(ArgumentError, /needs its tool_calls/)
  end

  it 'saves the calls between content and reasoning, and reasoning last' do
    calls = [{ id: 'c1' }]
    turn = described_class.new(content: nil, tool_calls: calls, reasoning: 'thinking')

    expect(turn.to_h.keys).to eq(%i[role content tool_calls reasoning])
    expect(turn.tool_calls).to eq(calls)
  end
end
