# frozen_string_literal: true

require 'spec_helper'
require 'chain'

# A tool result: the answer to ONE call, identified by its id. The keys are the byte
# order messages.json is written in (#803).
RSpec.describe Chain::ToolResult do
  it 'refuses a result with no call to answer' do
    # A missing id is Ruby's own missing keyword; an empty one is the shape's rule.
    expect { described_class.new(content: 'x') }.to raise_error(ArgumentError)
    expect { described_class.new(tool_call_id: '', content: 'x') }
      .to raise_error(ArgumentError, /id of the call/)
  end

  # The images are written only when there are any, and always last: a committed
  # chain is text state, so an empty payload must not become an empty key.
  it 'saves the images only when there are any, and always last' do
    bare = described_class.new(tool_call_id: 'c1', content: 'x')
    expect(bare.to_h.keys).to eq(%i[role tool_call_id content])

    shot = described_class.new(tool_call_id: 'c1', content: 'shot',
                               images: [{ mime_type: 'image/png', base64: 'AAA' }])
    expect(shot.to_h.keys).to eq(%i[role tool_call_id content images])
  end

  # A committed chain is text state: the model has seen the images by now. The strip
  # is a REPLACEMENT because an entry is frozen, and the text that says where the
  # image went is what stays.
  it 'strips the inline payload but keeps the text' do
    stripped = described_class.new(tool_call_id: 'c1', content: 'shot',
                                   images: [{ base64: 'AAA' }]).without_images

    expect(stripped.images).to be_nil
    expect(stripped.content).to eq('shot')
    expect(stripped.to_h).to eq(role: 'tool', tool_call_id: 'c1', content: 'shot')
  end
end
