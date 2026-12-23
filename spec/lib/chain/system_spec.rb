# frozen_string_literal: true

require 'spec_helper'
require 'chain'

# The system prompt, and the note the harness adds beside one. The keys are the
# byte order messages.json is written in (#803).
RSpec.describe Chain::System do
  it 'saves as role and content, in that order' do
    entry = described_class.new(content: 'sys')

    expect(entry.to_h.keys).to eq(%i[role content])
    expect(entry.to_h).to eq(role: 'system', content: 'sys')
  end
end
