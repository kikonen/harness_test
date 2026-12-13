# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'fileutils'
require 'tmpdir'
require 'json'
require 'commands/sessions_command'

# issue #276: listing saved sessions is path + JSON reading, so it needs no
# harness at all - CLI's --list-sessions runs this command before any Harness is
# constructed (the old path built a whole Harness, minting a fresh random session
# id on the way to reading a few files).
RSpec.describe Commands::SessionsCommand do
  let(:workdir) { Dir.mktmpdir('sessions-cmd-spec') }
  let(:sid) { 'f7931611-30b4-4b4b-aec6-f7083ef2942a' }
  let(:fixed_saved_at) { Time.new(2026, 1, 1, 10, 0, 0) }

  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  def seed_saved_session(id, saved_at: fixed_saved_at, messages: 1)
    dir = File.join(workdir, '.harness', 'sessions', id)
    FileUtils.mkdir_p(dir)
    data = { session_id: id, workdir: workdir,
             messages: Array.new(messages) { |i| { role: 'user', content: "m#{i}" } },
             files: ['lib/a.rb'] }
    path = File.join(dir, 'session.json')
    File.write(path, JSON.generate(data))
    File.utime(saved_at, saved_at, path)
  end

  # No Harness: the command must not need one.
  def run_command
    io      = StringIO.new
    command = described_class.new(locator: SessionLocator.new(workdir),
                                  ui: UI::Console.new(stdout: io))
    command.handle('')
    io.string
  end

  # Split a markdown table row (`| a | b |`) into its cells. The field
  # boundaries survive to the output as real delimiters - the point of #474 -
  # rather than a fused string a sink would have to regex apart.
  def split_table_row(line)
    line.strip.sub(/\A\|/, '').sub(/\|\z/, '').split(/\s*\|\s*/).map(&:strip)
  end

  # The listing is a :table (#474). This sink has no palette, so it renders the
  # raw markdown table form (the re-lay-out-able DATA the buffer keeps; a colored
  # sink would get the kramdown box instead). Columns are asserted by splitting
  # each row on the | delimiters - the field boundaries survive to the output,
  # robust to the tmpdir's variable workdir width.
  it 'lists a saved session as a markdown :table (header, rule, one row)' do
    seed_saved_session(sid)

    lines = run_command.lines.map(&:chomp)

    expect(lines).to include('Saved sessions (1):')
    header = lines.find { |l| l.start_with?('|') && l.include?('workdir') }
    expect(split_table_row(header)).to eq(%w[id tag saved messages files jobs workdir])
    expect(lines).to include(a_string_matching(/\A\| [-| ]+\|\z/)) # the markdown rule row
    row = lines.find { |l| l.include?(sid) }
    # The jobs column is a per-job breakdown; a #207 flat session is the
    # degenerate one-job case (job 0), rendered as its own row.
    expect(split_table_row(row)).to eq([sid, '', '2026-01-01 10:00:00', '1', '1', 'job 0: 1', workdir])
    # The footer names the launcher the user actually types and no model: a
    # resumed run restores its own model profile.
    expect(lines.last).to include('`bin/harness --resume <id>`')
  end

  it 'names the sessions dir when nothing is saved' do
    sessions_dir = File.join(workdir, '.harness', 'sessions')

    # A :note now owns the wrap, so a long path lands on a continuation line;
    # rejoin the renderer's lines before matching the sentence.
    out = run_command.lines.map(&:chomp).map { |l| l.delete_prefix("  ") }.join(" ")

    expect(out).to eq("No saved sessions (#{sessions_dir}).")
  end

  it 'creates no session directory while listing' do
    seed_saved_session(sid)
    run_command

    expect(Dir.children(File.join(workdir, '.harness', 'sessions'))).to eq([sid])
  end

  # issue #670: the tag column names a session so a listing is readable without
  # eyeballing the id, and it is blank for a session that never set one.
  it 'shows the tag in its own column (blank when none is set)' do
    tagged = 'bbbbbbbb-1111-2222-3333-444444444444'
    dir = File.join(workdir, '.harness', 'sessions', tagged)
    FileUtils.mkdir_p(dir)
    File.write(
      File.join(dir, 'session.json'),
      JSON.generate({ session_id: tagged, workdir:, tag: 'auth-refactor',
                      messages: [{ role: 'user', content: 'm0' }] })
    )
    seed_saved_session(sid)

    rows = run_command.lines.map(&:chomp)
    tagged_row = rows.find { |l| l.include?(tagged) }
    plain_row  = rows.find { |l| l.include?(sid) }

    expect(split_table_row(tagged_row)).to include('auth-refactor')
    expect(split_table_row(tagged_row)[1]).to eq('auth-refactor')
    expect(split_table_row(plain_row)[1]).to eq('')
  end

  # issue #548: a layered system's conversations are per-job, so the jobs column
  # is one row per job (the renderer stacks a multi-line cell), each with its own
  # recorded message count. A single fused "messages" number would be meaningless.
  def seed_layered_system(id, jobs: [0, 1])
    dir = File.join(workdir, '.harness', 'sessions', id)
    FileUtils.mkdir_p(dir)
    run_data = {
      session_id: id, workdir:, foreground_job: 0, next_id: jobs.max + 1,
      jobs: jobs.each_with_index.map do |j, i|
        { id: j, dir: "jobs/#{j}", messages: i + 1 }
      end
    }
    File.write(File.join(dir, 'system.json'), JSON.generate(run_data))
  end

  it 'renders one jobs-row per job for a layered system' do
    seed_layered_system(sid)

    rows = run_command.lines.map(&:chomp).select { |l| l.include?('job ') }
    expect(rows.map { |l| split_table_row(l)[5] }).to eq(['job 0: 1', 'job 1: 2'])
    # The session id and workdir appear only on the first stacked row.
    first = rows.first
    expect(split_table_row(first)[0]).to eq(sid)
  end
end
