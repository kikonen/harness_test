# frozen_string_literal: true

require 'spec_helper'
require 'chain'

# What the user said. The keys are the byte order messages.json is written in (#803).
RSpec.describe Chain::User do
  it 'saves as role and content, in that order' do
    entry = described_class.new(content: 'do the thing')

    expect(entry.to_h.keys).to eq(%i[role content])
    expect(entry.to_h).to eq(role: 'user', content: 'do the thing')
  end
end
