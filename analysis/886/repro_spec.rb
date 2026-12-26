# frozen_string_literal: true

# Issue #886 evidence: the RECORD half of a save - system.json, and each job's own
# job.json / replay.json - was written with a bare File.write, which truncates
# before it writes. What each reader does with each on-disk state, against the real
# SessionLocator:
#
#   file          state      /sessions        resume
#   system.json   complete   listed           ok
#   system.json   truncated  SILENTLY GONE    raises JSON::ParserError
#   job.json      truncated  listed           raises JSON::ParserError
#   replay.json   truncated  listed           raises JSON::ParserError
#   job/replay    missing    listed           benign fallback
#
# A truncated system.json fails TWICE, and one of the failures is silent: #list and
# #search each rescue the entry away and compact it, so the run stops being listed
# at all with no error, while a resume on the same directory raises. A missing
# job.json / replay.json is benign (the index entry and [] stand in), which is
# unlike #881's messages.json where missing read as [] in silence - so the four-step
# "move the old aside" shape would buy nothing here either.
#
# The fix's own behaviour is spec/lib/atomic_write_spec.rb (the mechanism),
# spec/lib/system_record_spec.rb and spec/lib/system_saver_spec.rb (that the record
# half routes through it). This file is the hazard those prevent.
#
# Run from a fresh clone (rspec, not the suite - bin/rspec runs spec/ only):
#   bundle exec rspec analysis/886/repro_spec.rb

require 'spec_helper'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'session_locator'

REPRO_SESSION_ID = 'aaaaaaaa-0000-0000-0000-000000000000'
SYSTEM_JSON = JSON.generate(
  tag: 't', workdir: '/w', jobs: [{ id: 0, messages: 2, status: 'finished' }]
)
JOB_JSON = JSON.generate(id: 0, kind: 'main', status: 'finished', launch: 'spawn')
REPLAY_JSON = JSON.generate([{ role: 'user', content: 'hi' }])
JOB_SESSION_JSON = JSON.generate(
  messages: [{ role: 'user', content: 'hi' }], version: 1, created_at: 'x'
)

RSpec.describe 'a truncated record is fatal, and a truncated system.json is silent (#886)' do
  # A real job dir and the real locator, so nothing here is a double. A nil payload
  # writes nothing at all - the missing state.
  def with_records(system: SYSTEM_JSON, job: JOB_JSON, replay: REPLAY_JSON)
    Dir.mktmpdir do |dir|
      locator = SessionLocator.new(dir, session_id: REPRO_SESSION_ID)
      {
        locator.system_file_path => system,
        locator.job_session_file_path(0) => JOB_SESSION_JSON,
        locator.job_file_path(0) => job,
        locator.job_replay_file_path(0) => replay
      }.each do |path, body|
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, body) unless body.nil?
      end
      yield locator
    end
  end

  def truncated(text)
    text[0, text.length / 2]
  end

  it 'a complete record lists and resumes' do
    with_records do |locator|
      expect(locator.list.size).to eq(1)
      expect(locator.job_restores.size).to eq(1)
    end
  end

  # The silent half: #list rescues the entry away and compacts it, so the run is
  # gone from /sessions with no error at all.
  it 'a truncated system.json makes the session VANISH from /sessions' do
    with_records(system: truncated(SYSTEM_JSON)) do |locator|
      expect(locator.list).to eq([])
    end
  end

  it 'a truncated system.json still RAISES on resume' do
    with_records(system: truncated(SYSTEM_JSON)) do |locator|
      expect { locator.read_system }.to raise_error(JSON::ParserError)
      expect { locator.job_restores }.to raise_error(JSON::ParserError)
    end
  end

  it 'a truncated job.json raises on resume but still lists' do
    with_records(job: truncated(JOB_JSON)) do |locator|
      expect(locator.list.size).to eq(1)
      expect { locator.job_restores }.to raise_error(JSON::ParserError)
    end
  end

  it 'a truncated replay.json raises on resume but still lists' do
    with_records(replay: truncated(REPLAY_JSON)) do |locator|
      expect(locator.list.size).to eq(1)
      expect { locator.job_restores }.to raise_error(JSON::ParserError)
    end
  end

  it 'a missing job.json and replay.json fall back instead of raising' do
    with_records(job: nil, replay: nil) do |locator|
      expect(locator.list.size).to eq(1)
      expect(locator.job_restores.size).to eq(1)
    end
  end
end
