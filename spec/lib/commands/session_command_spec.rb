# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'job_registry'
require 'commands/session_command'

RSpec.describe Commands::SessionCommand do
  # A locator double: /session reads the session id, tag and log file off it
  # (issue #786), so the default run supplies all three.
  def stub_locator(session_id:, tag: nil,
                   log_file: '.harness/logs/sess-default-context.log')
    Object.new.tap do |l|
      l.define_singleton_method(:session_id) { session_id }
      l.define_singleton_method(:tag) { tag }
      l.define_singleton_method(:session_log_path) { log_file }
      l.define_singleton_method(:relative_path) { |path| path }
    end
  end

  # The summary stub takes ONLY the arguments the command is allowed to pass
  # (session facts the run supplies): a leftover process_id argument would
  # raise, which is the pin that /session no longer carries the pid (#786).
  def run_command(summary, locator: stub_locator(session_id: 'sess-default', tag: 'tag-default'))
    session = Object.new
    session.define_singleton_method(:summary) do |session_id: nil, tag: nil, log_file: nil|
      @session_id = session_id
      @tag        = tag
      @log_file   = log_file
      summary
    end
    session.define_singleton_method(:session_id_seen) { @session_id }
    session.define_singleton_method(:tag_seen) { @tag }
    session.define_singleton_method(:log_file_seen) { @log_file }
    turn_engine = Object.new
    turn_engine.define_singleton_method(:session) { session }
    turn_engine.define_singleton_method(:markdown_max_width) { nil }
    stdout = StringIO.new
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, turn_engine:)
    described_class.new(registry:, file_list: nil, locator:,
                        ui: UI::Console.new(stdout: stdout)).handle('')
    [stdout.string, session]
  end
  # Session#summary now returns structured rows, so /session prints them as a
  # markdown table (raw markdown here - this console has no palette). A table is
  # the DATA form #474 keeps in the buffer, so a browser can re-render it.
  def split_row(line)
    line.strip.sub(/\A\|/, '').sub(/\|\z/, '').split(/\s*\|\s*/).map(&:strip)
  end

  it 'prints the summary as a field/value table' do
    out, = run_command([{ field: 'Session id', value: 'abc12345' },
                       { field: 'Messages', value: '12' }])
    lines = out.lines.map(&:chomp)

    expect(split_row(lines[0])).to eq(%w[field value])
    expect(split_row(lines[2])).to eq(['Session id', 'abc12345'])
    expect(split_row(lines[3])).to eq(['Messages', '12'])
  end

  # The summary rows are the data method's, so adding a row here would make
  # /session disagree with what /save reports.
  it 'adds nothing around the summary table' do
    out, = run_command([{ field: 'x', value: 'y' }])
    data_rows = out.lines.map(&:chomp)[2..].map { |l| split_row(l) }
    expect(data_rows).to eq([%w[x y]])
  end

  # issue #786: the log file is a session fact - named by the session id, so it
  # is read off the run's locator (relative to the workdir) and handed to the
  # summary beside the id and tag it belongs to.
  it 'supplies the session log file to the summary' do
    _, session = run_command([{ field: 'x', value: 'y' }])

    expect(session.log_file_seen).to eq('.harness/logs/sess-default-context.log')
  end

  # The session id is a run fact from the locator (the session carries none), so
  # the command supplies it - without it /session shows no id, as it did before.
  it 'supplies the run session id to the summary' do
    locator = stub_locator(session_id: 'sess-9be7')
    _, session = run_command([{ field: 'x', value: 'y' }], locator:)

    expect(session.session_id_seen).to eq('sess-9be7')
  end

  # issue #670: the tag is a run fact from the locator too, so /session can show
  # it beside the id.
  it 'supplies the run tag to the summary' do
    locator = stub_locator(session_id: 'sess-9be7', tag: 'auth-refactor')
    _, session = run_command([{ field: 'x', value: 'y' }], locator:)

    expect(session.tag_seen).to eq('auth-refactor')
  end

  it 'declares its HELP entry in the session group' do
    help = described_class::HELP

    expect(help.usage).to eq('session')
    expect(help.group).to eq(:session)
    expect(help.see_also).to include('session-clear', 'ctx', 'about')
  end
end
