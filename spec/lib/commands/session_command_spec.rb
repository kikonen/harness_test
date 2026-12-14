# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'job_registry'
require 'commands/session_command'

RSpec.describe Commands::SessionCommand do
  # A locator double: /session reads the session id and tag off it, so the default
  # run supplies one (the command dereferences it without a safe-nav now).
  def stub_locator(session_id:, tag: nil)
    Object.new.tap do |l|
      l.define_singleton_method(:session_id) { session_id }
      l.define_singleton_method(:tag) { tag }
    end
  end

  def run_command(summary, locator: stub_locator(session_id: 'sess-default', tag: 'tag-default'))
    session = Object.new
    session.define_singleton_method(:summary) do |process_id: nil, session_id: nil, tag: nil|
      @process_id = process_id
      @session_id = session_id
      @tag        = tag
      summary
    end
    session.define_singleton_method(:process_id_seen) { @process_id }
    session.define_singleton_method(:session_id_seen) { @session_id }
    session.define_singleton_method(:tag_seen) { @tag }
    harness = Object.new
    harness.define_singleton_method(:session) { session }
    harness.define_singleton_method(:markdown_max_width) { nil }
    stdout = StringIO.new
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, harness:)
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

  # issue #527: the pid is a run fact the command supplies, because Session is the
  # per-LLM conversation and must not know the OS process.
  it 'supplies the process id with a kill hint (issue #527)' do
    _, session = run_command([{ field: 'x', value: 'y' }])
    hint = Gem.win_platform? ? "taskkill /PID #{Process.pid} /T /F" : "kill #{Process.pid}"

    expect(session.process_id_seen).to eq("#{Process.pid} (#{hint})")
  end

  # The session id is a run fact from the locator (the session carries none), so
  # the command supplies it - without it /session shows no id, as it did before.
  it 'supplies the run session id to the summary' do
    locator = Object.new
    locator.define_singleton_method(:session_id) { 'sess-9be7' }
    locator.define_singleton_method(:tag) { nil }
    _, session = run_command([{ field: 'x', value: 'y' }], locator:)

    expect(session.session_id_seen).to eq('sess-9be7')
  end

  # issue #670: the tag is a run fact from the locator too, so /session can show
  # it beside the id.
  it 'supplies the run tag to the summary' do
    locator = Object.new
    locator.define_singleton_method(:session_id) { 'sess-9be7' }
    locator.define_singleton_method(:tag) { 'auth-refactor' }
    _, session = run_command([{ field: 'x', value: 'y' }], locator:)

    expect(session.tag_seen).to eq('auth-refactor')
  end

  it 'declares its HELP entry in the session group' do
    help = described_class::HELP

    expect(help.usage).to eq('session')
    expect(help.group).to eq(:session)
    expect(help.see_also).to include('session-clear', 'ctx')
  end
end
