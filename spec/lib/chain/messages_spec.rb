# frozen_string_literal: true

require 'spec_helper'
require 'chain'

# Chain::Messages is the working chain and its only writer (issue #801). Session
# holds one and forwards to it; these specs cover its own surface - the appenders,
# the reads, the rewrites that replace an entry instead of editing it, the freezing
# that makes a reader unable to corrupt the chain (#802), and the snapshot a caller
# can be handed.
RSpec.describe Chain::Messages do
  let(:chain) { described_class.new(system_prompt: 'sys') }

  def roles
    chain.to_a.map(&:role)
  end

  describe 'the appenders' do
    it 'builds one entry per thing the turn_engine adds' do
      chain.user('do the thing')
      chain.assistant_turn({ role: 'assistant', content: nil,
                             tool_calls: [{ id: 'c1', function: { name: 'x' } }] })
      chain.tool_result({ role: 'tool', tool_call_id: 'c1', content: 'done' })
      chain.assistant('all done')
      chain.system_note('a fact')

      expect(chain.to_a.map(&:class)).to eq([
        Chain::System, Chain::User, Chain::ToolCall,
        Chain::ToolResult, Chain::Assistant, Chain::System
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
      expect(chain.first).to be_a(Chain::System)
      expect(chain.first.to_h).to eq(role: 'system', content: 'sys')
    end
  end

  describe '#replace_with' do
    it 'swaps the array, so anything holding the chain never goes stale' do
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
      expect(chain.count { |m| m.is_a?(Chain::User) }).to eq(2)
    end
  end
end
