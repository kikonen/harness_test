# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'fileutils'
require 'tmpdir'
require 'json'
require 'session_locator'
require 'commands/tag_command'

# issue #670: /tag sets the session's short, unique label - shown beside the id
# and usable with --resume. It is a pure state write on the run's SessionLocator,
# so it runs mid-turn and needs no harness beyond the locator.
RSpec.describe Commands::TagCommand do
  let(:workdir) { Dir.mktmpdir('tag-cmd-spec') }
  let(:sid) { 'f7931611-30b4-4b4b-aec6-f7083ef2942a' }

  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  def run(args, locator)
    io = StringIO.new
    described_class.new(file_list: nil, locator:, ui: UI::Console.new(stdout: io))
                      .handle(args)
    io.string
  end

  # Seed a saved session carrying a tag, so uniqueness can collide with it.
  def seed_tag(id, tag)
    dir = File.join(workdir, '.harness', 'sessions', id)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'system.json'),
               JSON.generate({ session_id: id, workdir:, tag:, messages: [] }))
  end

  def locator
    SessionLocator.new(workdir, session_id: sid)
  end

  it 'says none is set on a bare /tag with no tag' do
    expect(run('', locator)).to include('No tag set')
  end

  it 'sets a tag and shows it back on a later bare /tag' do
    loc = locator
    out = run('auth-refactor', loc)

    expect(out).to include('Tag set to auth-refactor')
    expect(loc.tag).to eq('auth-refactor')
    expect(run('', loc)).to include('auth-refactor')
  end

  it 'clears a tag with /tag default' do
    loc = locator
    run('keep-me', loc)
    out = run('default', loc)

    expect(out).to include('Tag cleared (was keep-me)')
    expect(loc.tag).to be_nil
  end

  it 'rejects an invalid label (bad characters) and keeps the tag unset' do
    loc = locator
    out = run('bad$tag', loc) # one token; '$' is not an allowed character

    expect(out).to include('Invalid tag')
    expect(loc.tag).to be_nil
  end

  it 'rejects a label already used by another saved session' do
    seed_tag('aaaaaaaa-1111-2222-3333-444444444444', 'taken-tag')
    loc = locator

    out = run('taken-tag', loc)

    expect(out).to include('already used by another saved session')
    expect(loc.tag).to be_nil
  end

  # Uniqueness is per working directory, and the run's OWN session is excluded:
  # re-setting the same tag on the current run must not collide with itself.
  it 'lets the run keep its own tag (its session is not a collision)' do
    seed_tag(sid, 'mine')
    loc = locator

    out = run('mine', loc)

    expect(out).to include('Tag set to mine')
    expect(loc.tag).to eq('mine')
  end

  it 'declares its HELP entry in the session group' do
    help = described_class::HELP

    expect(help.usage).to eq('tag [label|default]')
    expect(help.usage.split(/\s+/).first).to eq('tag')
    expect(help.group).to eq(:session)
    expect(help.see_also).to include('sessions', 'save')
  end
end
