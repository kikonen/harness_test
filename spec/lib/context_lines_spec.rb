# frozen_string_literal: true

require 'spec_helper'
require 'context_lines'
require 'session'

# The spinner/modeline context text (issue #582). Issue #624: every DISPLAY
# consumer reads the CURRENT chain size (anchor + appended tool results), not
# the last measured request's size - so the spinner cannot read low while
# in-loop compaction fires on the true size.
RSpec.describe ContextLines do
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:lines)   { described_class.new(session:, window_source: -> { 1000 }) }

  # Server measured 500 tokens over the chain; then a 200-char tool result
  # (+50 estimated tokens) was appended after the measurement.
  def measured_then_grown
    session.add_user('hello')
    session.record_stats(prompt_tokens: 500)
    session.record_prompt_tokens(500, session.chain.size)
    session.chain.tool_result({ role: 'tool', tool_call_id: 't1', content: 'x' * 200 })
  end

  describe '#indicator' do
    it 'is nil with nothing to measure' do
      expect(lines.indicator).to be_nil
    end

    it 'shows the measured chain with no estimate mark when nothing grew' do
      session.add_user('hello')
      session.record_stats(prompt_tokens: 500)
      session.record_prompt_tokens(500, session.chain.size)

      expect(lines.indicator).to eq('🧠 ctx 500/1000 (50%)')
    end

    it 'includes tool results appended after the measurement, marked ~' do
      measured_then_grown

      expect(lines.indicator).to eq('🧠 ctx ~550/1000 (55%)')
    end
  end

  describe '#live' do
    it 'tracks the current chain even without an explicit messages argument' do
      measured_then_grown

      expect(lines.live).to eq('🧠 ~55% (1K)')
    end
  end

  describe '#usage' do
    it 'measures the current chain against the trigger' do
      measured_then_grown

      expect(lines.usage(600)[:tokens]).to eq(550)
      expect(lines.usage(600)[:due]).to be false

      session.chain.tool_result({ role: 'tool', tool_call_id: 't2', content: 'y' * 400 })
      expect(lines.usage(600)[:due]).to be true
    end
  end
end
