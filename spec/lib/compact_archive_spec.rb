# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'compact_archive'
require 'session_locator'

# Issue #611: a compaction drops the old chain out of session.json; each dropped
# chain is parked beside the job that produced it, and the dir is kept bounded.
RSpec.describe CompactArchive do
  def workdir
    @workdir ||= Dir.mktmpdir('compact-archive-spec')
  end

  after { FileUtils.remove_entry(@workdir) if @workdir && File.directory?(@workdir) }

  def archive(session_id, job_id: 0, keep: described_class::DEFAULT_KEEP)
    described_class.new(SessionLocator.new(workdir, session_id:), job_id:, keep:)
  end

  def trace_dir(session_id, job_id: 0)
    File.join(SessionLocator.new(workdir, session_id:).job_dir(job_id), 'compacts')
  end

  describe '#write' do
    it 'files the chain under the job dir and reports a workdir-relative path' do
      path = archive('sess-1').write([{ role: 'user', content: 'old work' }])

      expect(path).to eq(File.join('.harness', 'sessions', 'sess-1', 'jobs', '0',
                                   'compacts', 'compact-1.json'))
      saved = JSON.parse(File.read(File.join(trace_dir('sess-1'), 'compact-1.json')))
      expect(saved).to eq([{ 'role' => 'user', 'content' => 'old work' }])
    end

    it 'files each job chain in that job OWN dir' do
      archive('sess-1', job_id: 3).write([{ role: 'user', content: 'child' }])

      expect(File.file?(File.join(trace_dir('sess-1', job_id: 3), 'compact-1.json')))
        .to be(true)
    end

    it 'numbers each trace past the last one, never clobbering an earlier one' do
      a = archive('sess-1')
      a.write([{ role: 'user', content: 'first' }])
      # A fresh object over the same dir still continues the sequence.
      path = described_class.new(SessionLocator.new(workdir, session_id: 'sess-1'))
                           .write([{ role: 'user', content: 'second' }])

      expect(File.basename(path)).to eq('compact-2.json')
      expect(File.read(File.join(workdir, path))).to include('second')
    end
  end

  describe '#prune (the window that bounds the dir)' do
    def names(session_id, job_id: 0)
      Dir.glob(File.join(trace_dir(session_id, job_id: job_id), '*.json'))
         .map { |p| File.basename(p) }
         .sort_by { |n| n[/-(\d+)\.json/, 1].to_i }
    end

    it 'keeps the newest keep entries by sequence number, not by mtime' do
      a = archive('sess-1', keep: 3)
      5.times { |i| a.write([{ role: 'user', content: "t#{i}" }]) }

      removed = a.prune

      expect(removed.size).to eq(2)
      expect(names('sess-1')).to eq(%w[compact-3.json compact-4.json compact-5.json])
    end

    it 'removes nothing while the dir is inside the window' do
      a = archive('sess-1', keep: 10)
      3.times { |_i| a.write([{ role: 'user', content: 'x' }]) }

      expect(a.prune).to eq([])
      expect(names('sess-1').size).to eq(3)
    end

    it 'prunes only THIS job dir' do
      other = archive('sess-1', job_id: 3, keep: 10)
      own   = archive('sess-1', job_id: 0, keep: 1)
      3.times { |_i| other.write([{ role: 'user', content: 'x' }]) }
      3.times { |_i| own.write([{ role: 'user', content: 'x' }]) }

      own.prune

      expect(names('sess-1', job_id: 0).size).to eq(1)
      expect(names('sess-1', job_id: 3).size).to eq(3)
    end

    it 'is a no-op when the window is disabled (0 or negative)' do
      a = archive('sess-1', keep: 0)
      3.times { |_i| a.write([{ role: 'user', content: 'x' }]) }

      expect(a.prune).to eq([])
      expect(names('sess-1').size).to eq(3)
    end

    it 'is a no-op when the dir does not exist yet' do
      expect(archive('never-used').prune).to eq([])
    end
  end
end
