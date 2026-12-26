# frozen_string_literal: true

# Issue #881 evidence: the three states a job's messages.json can be in on disk,
# and what the real reader does with each. A plain File.write truncates before it
# writes, so a kill inside that window leaves the MIDDLE state - and that state is
# not recoverable, it raises:
#
#   complete  -> the chain
#   truncated -> raises JSON::ParserError
#   missing   -> [], silently
#
# That table is also why "write new, rename old aside, rename new in, delete old"
# is not the fix: its gap is the MISSING row, the silent one. Writing <path>.tmp
# and renaming it into place makes only the first and third reachable.
#
# The fix's mechanism is spec/lib/atomic_write_spec.rb and its routing through a
# save is spec/lib/session_manager_spec.rb ('the save writes through AtomicWrite
# (issue #881)'). This file is the hazard it prevents - the claim the whole change
# rests on, measured against SessionLocator itself.
#
# Run from a fresh clone (rspec, not the suite - bin/rspec runs spec/ only):
#   bundle exec rspec analysis/881/repro_spec.rb

require 'spec_helper'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'session_locator'

REPRO_SESSION_ID = 'aaaaaaaa-0000-0000-0000-000000000000'
CHAIN = JSON.generate([{ role: 'user', content: 'hello' }])
TRUNCATED = '[{"role":"user","content":"hel'

RSpec.describe 'a truncated chain is fatal to read (#881)' do
  # A real job dir and the real locator, so nothing here is a double. A nil
  # payload writes nothing at all - the MISSING row.
  def with_chain(payload)
    Dir.mktmpdir do |dir|
      locator = SessionLocator.new(dir, session_id: REPRO_SESSION_ID)
      path = locator.job_messages_file_path(7)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, payload) if payload
      yield locator
    end
  end

  it 'a complete chain reads back' do
    with_chain(CHAIN) do |locator|
      expect(locator.job_chain_messages(7).map { |m| m[:content] }).to eq(['hello'])
    end
  end

  it 'a TRUNCATED chain raises - the state a killed File.write leaves' do
    with_chain(TRUNCATED) do |locator|
      expect { locator.job_chain_messages(7) }.to raise_error(JSON::ParserError)
    end
  end

  it 'a MISSING chain reads as [] in silence' do
    with_chain(nil) do |locator|
      expect(locator.job_chain_messages(7)).to eq([])
    end
  end

  # The resume path reads the chain through #job_restore_hash, so the truncated
  # state is fatal to a resume too, not only to sessions.search.
  it 'the resume hash raises on the truncated state as well' do
    with_chain(TRUNCATED) do |locator|
      expect { locator.job_restore_hash(7) }.to raise_error(JSON::ParserError)
    end
  end
end
