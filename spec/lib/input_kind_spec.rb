# frozen_string_literal: true

require 'spec_helper'
require 'input_kind'

RSpec.describe InputKind do
  describe '.of' do
    it 'classifies a bang line as :bang' do
      expect(described_class.of('! echo hi')).to eq(:bang)
      expect(described_class.of('!')).to eq(:bang)
    end

    it 'classifies a slash line as :slash' do
      expect(described_class.of('/yolo on')).to eq(:slash)
      expect(described_class.of('/')).to eq(:slash)
    end

    it 'classifies anything else as :text' do
      expect(described_class.of('please steer left')).to eq(:text)
      expect(described_class.of('')).to eq(:text)
      expect(described_class.of('   ')).to eq(:text)
    end

    it 'ignores surrounding whitespace when classifying' do
      expect(described_class.of("  ! ls  ")).to eq(:bang)
      expect(described_class.of("  /ctx\n")).to eq(:slash)
    end

    it 'only the leading sigil counts' do
      expect(described_class.of('run ! this')).to eq(:text)
      expect(described_class.of('see /help first')).to eq(:text)
    end
  end
end
