# frozen_string_literal: true

require 'spec_helper'
require 'ui'

# issue #827: under ACP stdout is the protocol's wire and stderr belongs to the
# client, so the console's lines go into the session log - through the run's ONE
# logger, never a second writer on the file (SessionLogger's memo, analysis/548).
RSpec.describe UI::LogSink do
  let(:logger) { instance_double('Logger') }
  subject(:sink) { described_class.new(logger) }

  it 'writes a line to the logger, its arguments joined' do
    expect(logger).to receive(:info).with('a line')
    sink.puts 'a line'
  end

  it 'gives every argument its own log line, as IO#puts does' do
    expect(logger).to receive(:info).with('one')
    expect(logger).to receive(:info).with('two')
    sink.puts 'one', 'two'
  end

  it 'logs nothing for a bare puts (a blank line on a terminal)' do
    expect(logger).not_to receive(:info)
    sink.puts
  end

  it 'writes print through the same logger' do
    expect(logger).to receive(:info).with('no newline')
    sink.print 'no newline'
  end

  it 'has nothing of its own to flush' do
    expect { sink.flush }.not_to raise_error
  end
end