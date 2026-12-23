# frozen_string_literal: true

require 'spec_helper'
require 'chain'

# Chain::Message is the base of the five entry shapes (issue #803). What it owns is
# the contract every shape shares: a parsed entry becomes its shape HERE, so a
# malformed one raises where it is built instead of turning into a nil at some
# reader three files later; a key no current shape writes survives, so resuming an
# older save cannot drop part of the conversation; and entries compare by VALUE,
# which is what lets the token anchor's prefix match still match after a restore.
RSpec.describe Chain::Message do
  it 'refuses an entry whose role names no shape' do
    expect { described_class.from_h(role: 'developer', content: 'x') }
      .to raise_error(ArgumentError, /unknown role/)
  end

  it 'refuses an entry carrying another role\'s key' do
    expect { described_class.from_h(role: 'assistant', content: 'x', tool_call_id: 'c1') }
      .to raise_error(ArgumentError, /carries tool_call_id/)
    expect { described_class.from_h(role: 'system', content: 'x', tool_calls: []) }
      .to raise_error(ArgumentError, /carries tool_calls/)
  end

  # A save written by an older harness may carry a key no builder writes any more.
  # Dropping it on the next save would silently lose part of the conversation.
  it 'keeps a key no current shape writes, so a resume cannot drop it' do
    entry = described_class.from_h(role: 'user', content: 'x', legacy_note: 'kept')

    expect(entry.to_h).to eq(role: 'user', content: 'x', legacy_note: 'kept')
  end

  it 'compares by value, so an anchored prefix still matches the chain' do
    expect(Chain::User.new(content: 'a')).to eq(Chain::User.new(content: 'a'))
    expect(Chain::User.new(content: 'a'))
      .not_to eq(Chain::User.new(content: 'b'))
  end
end
