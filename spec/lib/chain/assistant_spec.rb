# frozen_string_literal: true

require 'spec_helper'
require 'chain'

# A final answer: it carries no calls, so the turn it belongs to is over. The keys
# are the byte order messages.json is written in (#803).
RSpec.describe Chain::Assistant do
  # reasoning is written only when there is one, and always last: a key that came
  # and went would move the byte order of every save that has it.
  it 'saves reasoning only when there is one, and always last' do
    expect(described_class.new(content: 'done').to_h.keys).to eq(%i[role content])

    answer = described_class.new(content: nil, reasoning: 'thinking')
    expect(answer.to_h.keys).to eq(%i[role content reasoning])
    expect(answer.to_h).to eq(role: 'assistant', content: nil, reasoning: 'thinking')
  end
end
