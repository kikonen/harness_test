# frozen_string_literal: true

require 'spec_helper'

# Chain owns the working chain and is its only writer (issue #801). Session holds one
# and forwards to it; these specs cover Chain's own surface - the appenders, the reads,
# the rewrites that replace an entry instead of editing it, the freezing that makes a
# reader unable to corrupt the chain (#802), and the snapshot a caller can be handed.
#
# An entry is a Chain::Message (#803): these specs pin which class each shape becomes,
# the HASH shape it saves as (the byte order of messages.json), and that a malformed
# entry raises where it is built.
RSpec.describe Chain do
  let(:chain) { described_class.new(system_prompt: 'sys') }

  def roles
    chain.to_a.map(&:role)
  end

  describe 'the appenders' do
    it 'builds one entry per thing the harness adds' do
      chain.user('do the thing')
      chain.assistant_turn({ role: 'assistant', content: nil,
                             tool_calls: [{ id: 'c1', function: { name: 'x' } }] })
      chain.tool_result({ role: 'tool', tool_call_id: 'c1', content: 'done' })
      chain.assistant('all done')
      chain.system_note('a fact')

      expect(chain.to_a.map(&:class)).to eq([
        Chain::Message::System, Chain::Message::User, Chain::Message::ToolCall,
        Chain::Message::ToolResult, Chain::Message::Assistant, Chain::Message::System
      ])
      # The same entries as the shape they SAVE as: #to_h_array is the boundary the
      # session record and the LLM request are built from.
      expect(chain.to_h_array).to eq([
        { role: 'system', content: 'sys' },
        { role: 'user', content: 'do the thing' },
        { role: 'assistant', content: nil,
          tool_calls: [{ id: 'c1', function: { name: 'x' } }] },
        { role: 'tool', tool_call_id: 'c1', content: 'done' },
        { role: 'assistant', content: 'all done' },
        { role: 'system', content: 'Note: a fact' }
      ])
    end

    it 'starts on nothing but its system message' do
      expect(chain).to be_empty
      expect(chain.size).to eq(1)
      expect(chain.first).to be_a(Chain::Message::System)
      expect(chain.first.to_h).to eq(role: 'system', content: 'sys')
    end
  end

  describe '#replace_with' do
    it 'swaps the array, so anything holding the Chain never goes stale' do
      chain.user('hello')
      held = chain

      chain.replace_with([chain.system_message, { role: 'user', content: 'fresh' }])

      expect(held).to be(chain)
      expect(held.size).to eq(2)
      expect(roles).to eq(%w[system user])
    end

    it 'leaves the array a reader already holds intact' do
      chain.user('hello')
      held = chain.to_a

      chain.replace_with([chain.system_message])

      expect(held.map(&:content)).to eq(%w[sys hello])
      expect(chain.size).to eq(1)
    end
  end

  describe '#update_system_prompt' do
    it 'rewrites the first entry and keeps the rest' do
      chain.user('hello')
      chain.update_system_prompt('new rules')

      expect(chain.system_prompt).to eq('new rules')
      expect(chain.first.to_h).to eq(role: 'system', content: 'new rules')
      expect(chain.size).to eq(2)
    end
  end

  describe '#pending? / #empty?' do
    it 'is pending on an unanswered prompt, a lone tool result, or an open batch' do
      expect(chain).not_to be_pending

      chain.user('hi')
      expect(chain).to be_pending

      chain.assistant_turn({ role: 'assistant', content: nil,
                             tool_calls: [{ id: 'c1', function: { name: 'x' } }] })
      expect(chain).to be_pending

      chain.tool_result({ role: 'tool', tool_call_id: 'c1', content: 'done' })
      expect(chain).to be_pending

      chain.assistant('done')
      expect(chain).not_to be_pending
    end
  end

  describe '#strip_images' do
    it 'drops the base64 but keeps the text' do
      chain.tool_result({ role: 'tool', tool_call_id: 'c1', content: 'shot',
                          images: [{ mime_type: 'image/png', base64: 'AAA' }] })

      chain.strip_images

      expect(chain.last.images).to be_nil
      expect(chain.to_a.last.to_h).to eq(role: 'tool', tool_call_id: 'c1', content: 'shot')
    end
  end

  describe 'immutability (#802)' do
    it 'hands out a frozen array' do
      chain.user('hello')

      expect(chain.to_a).to be_frozen
      expect { chain.to_a << { role: 'user', content: 'x' } }.to raise_error(FrozenError)
    end

    it 'freezes an entry all the way down' do
      chain.assistant_turn({ role: 'assistant', content: nil,
                             tool_calls: [{ id: 'c1', function: { name: 'x' } }] })

      entry = chain.last
      expect(entry).to be_frozen
      expect(entry.tool_calls).to be_frozen
      expect(entry.tool_calls.first).to be_frozen
      expect { entry.tool_calls << { id: 'c2' } }.to raise_error(FrozenError)
    end

    it 'freezes the entries replace_with is handed from outside' do
      chain.replace_with([{ role: 'user', content: 'parsed from a save' }])

      expect(chain.to_a).to be_frozen
      expect(chain.last).to be_frozen
    end
  end

  describe '#snapshot' do
    it 'hands out a frozen view a caller cannot write to' do
      chain.user('hello')
      copy = chain.snapshot

      expect(copy.to_a).to eq(chain.to_a)
      expect { copy.to_a << { role: 'user', content: 'x' } }.to raise_error(FrozenError)
      expect { copy.user('x') }.to raise_error(FrozenError)
      expect(chain.size).to eq(2)
    end

    it 'shares its entries with the snapshot: there is nothing left to copy' do
      chain.user('hello')

      expect(chain.snapshot.to_a.last).to be(chain.to_a.last)
    end

    it 'is a view, not a live link: later appends do not reach it' do
      chain.user('hello')
      copy = chain.snapshot
      chain.user('world')

      expect(copy.size).to eq(2)
      expect(chain.size).to eq(3)
    end
  end

  describe 'Enumerable' do
    it 'iterates the chain' do
      chain.user('a')
      chain.user('b')

      expect(chain.map(&:content)).to eq(%w[sys a b])
      expect(chain.count { |m| m.is_a?(Chain::Message::User) }).to eq(2)
    end
  end

  # issue #803: the shape is named, so the two ends cannot disagree silently.
  describe 'Chain::Message (#803)' do
    it 'refuses an entry whose role names no shape' do
      expect { Chain::Message.from_h(role: 'developer', content: 'x') }
        .to raise_error(ArgumentError, /unknown role/)
    end

    it 'refuses an entry carrying another role\'s key' do
      expect { Chain::Message.from_h(role: 'assistant', content: 'x', tool_call_id: 'c1') }
        .to raise_error(ArgumentError, /carries tool_call_id/)
      expect { Chain::Message.from_h(role: 'system', content: 'x', tool_calls: []) }
        .to raise_error(ArgumentError, /carries tool_calls/)
    end

    it 'refuses a tool result with no call to answer' do
      # A missing id is Ruby's own missing keyword; an empty one is the shape's rule.
      expect { Chain::Message::ToolResult.new(content: 'x') }.to raise_error(ArgumentError)
      expect { Chain::Message::ToolResult.new(tool_call_id: '', content: 'x') }
        .to raise_error(ArgumentError, /id of the call/)
    end

    it 'refuses a tool-call turn with no calls' do
      expect { Chain::Message::ToolCall.new(content: nil, tool_calls: nil) }
        .to raise_error(ArgumentError, /needs its tool_calls/)
    end

    # A save written by an older harness may carry a key no builder writes any more.
    # Dropping it on the next save would silently lose part of the conversation.
    it 'keeps a key no current shape writes, so a resume cannot drop it' do
      chain.replace_with([{ role: 'user', content: 'x', legacy_note: 'kept' }])

      expect(chain.to_h_array).to eq([{ role: 'user', content: 'x', legacy_note: 'kept' }])
    end

    it 'leaves the keys a shape does write in the order it saves them' do
      turn = Chain::Message::ToolCall.new(content: nil, tool_calls: [{ id: 'c1' }],
                                          reasoning: 'thinking')

      expect(turn.to_h.keys).to eq(%i[role content tool_calls reasoning])
    end

    it 'compares by value, so an anchored prefix still matches the chain' do
      expect(Chain::Message::User.new(content: 'a')).to eq(Chain::Message::User.new(content: 'a'))
      expect(Chain::Message::User.new(content: 'a'))
        .not_to eq(Chain::Message::User.new(content: 'b'))
    end
  end
end