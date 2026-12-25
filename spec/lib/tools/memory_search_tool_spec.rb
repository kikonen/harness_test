# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'memories'
require 'tools/memory_search_tool'

RSpec.describe Tools::MemorySearchTool do
  def tool_with(dir)
    described_class.new(Memories.new(dir), logger: Logger.new(File::NULL))
  end

  it 'has the memory.search name and a query argument required' do
    tool = tool_with(Dir.mktmpdir)

    expect(tool.name).to eq('memory.search')
    expect(tool.namespace).to eq('memory')
    expect(tool.parameters[:required]).to eq(['query'])
  end

  it 'lists the matching memories as "name - description" under a match header' do
    Dir.mktmpdir do |dir|
      memories = Memories.new(dir)
      memories.add('consent', 'the shell consent postures')
      memories.add('build', 'run bundle exec rspec')

      out = tool_with(dir).execute('query' => 'consent')

      expect(out).to start_with('Memories matching "consent" (1)')
      expect(out).to include('consent - the shell consent postures')
    end
  end

  it 'matches names as well as bodies' do
    Dir.mktmpdir do |dir|
      Memories.new(dir).add('refactor-auth', 'text')

      out = tool_with(dir).execute('query' => 'refactor')

      expect(out).to include('refactor-auth - text')
    end
  end

  it 'matches a body a name does not carry' do
    Dir.mktmpdir do |dir|
      memories = Memories.new(dir)
      memories.add('consent', 'the shell postures and their dialogs')
      memories.add('build', 'run bundle exec rspec')

      out = tool_with(dir).execute('query' => 'postures')

      expect(out).to include('consent - the shell postures and their dialogs')
      expect(out).not_to include('run bundle exec rspec')
    end
  end

  it 'reports no match with the count stored' do
    Dir.mktmpdir do |dir|
      Memories.new(dir).add('one', 'text')

      tool = tool_with(dir)
      expect(tool).to receive(:status).with(:info, 'no memories match "absent"')
      expect(tool.execute('query' => 'absent'))
        .to eq('no memories match "absent" (1 stored)')
    end
  end

  it 'refuses an empty query and points at memory.list' do
    Dir.mktmpdir do |dir|
      tool = tool_with(dir)
      expect(tool).to receive(:status).with(:fail, 'empty query')
      out = tool.execute('query' => '   ')

      expect(out).to start_with('error:')
      expect(out).to include('non-empty query')
      expect(out).to include('memory.list')
    end
  end

  it 'never writes to $stdout (issue #40)' do
    Dir.mktmpdir do |dir|
      Memories.new(dir).add('one', 'body')

      expect { tool_with(dir).execute('query' => 'body') }.not_to output.to_stdout
    end
  end
end