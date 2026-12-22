# frozen_string_literal: true

require 'spec_helper'
require 'tools/note_tool'

RSpec.describe Tools::NoteTool do
  subject(:tool) { described_class.new(logger: Logger.new(File::NULL)) }

  it 'has the session.note name and a description free of grant mechanics' do
    expect(tool.name).to eq('session.note')
    expect(tool.description).not_to include('grant')
    expect(tool.namespace).to eq('session')
  end

  it 'acknowledges a note' do
    out = tool.execute('text' => 'lib/ granted write (recursive)')
    expect(out).to start_with('ok: noted')
  end

  it 'strips surrounding whitespace from the note' do
    out = tool.execute('text' => "  lib/ granted write (recursive)  ")
    expect(out).to eq('ok: noted 30 chars')
  end

  it 'rejects an empty note' do
    expect(tool.execute('text' => '   ')).to eq('error: empty note')
    expect(tool.execute({})).to eq('error: empty note')
  end
end
