# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'fileutils'
require 'logger'
require 'atomic_write'

# AtomicWrite is the one way this harness puts a record on disk (#881, #886).
# File.write TRUNCATES before it writes, and every reader here parses whatever
# exists - so a kill inside that window leaves a PARTIAL file that is a raise on
# resume, or (for system.json) a session that vanishes from /sessions in silence.
# These are the mechanism's own claims. That a SAVE routes through it is
# session_manager_spec.rb's, that the RECORD half does is system_record_spec.rb's.
RSpec.describe AtomicWrite do
  let(:log_io) { StringIO.new }
  let(:logger) { Logger.new(log_io) }

  # A target in a real temp dir, so the rename is a real rename.
  def with_target
    Dir.mktmpdir do |dir|
      yield File.join(dir, 'system.json'), dir
    end
  end

  def temps_in(dir)
    Dir.glob(File.join(dir, '*.tmp'))
  end

  it 'the temp already holds the whole payload when it is renamed' do
    with_target do |path, _dir|
      seen = []
      allow(File).to receive(:rename).and_wrap_original do |original, from, to|
        seen << [from, File.binread(from)] if to == path
        original.call(from, to)
      end

      described_class.write(path, 'whole payload', logger:)

      expect(seen.map(&:first)).to eq(["#{path}.tmp"])
      expect(seen.first.last).to eq(File.binread(path))
      expect(seen.first.last).to eq('whole payload')
    end
  end

  # The temp name is deterministic on purpose: nothing prunes a file inside a
  # session or job dir (#557 removes job DIRS), so the claim is that the next write
  # REUSES the stray instead of leaving one more per interrupted write.
  it 'an interrupted write leaves one stray the next write reuses' do
    with_target do |path, dir|
      allow(File).to receive(:rename).and_raise(Interrupt)
      begin
        described_class.write(path, 'first', logger:)
      rescue Interrupt
        nil
      end
      expect(temps_in(dir)).to eq(["#{path}.tmp"])

      allow(File).to receive(:rename).and_call_original
      described_class.write(path, 'second', logger:)

      expect(File.binread(path)).to eq('second')
      expect(temps_in(dir)).to be_empty
    end
  end

  # Windows refuses a rename while another handle holds the destination, and the
  # listing reads these files off the main thread, so the fallback is not
  # hypothetical: it has to land the payload, and say it did.
  it 'a refused rename still lands the payload and says so' do
    with_target do |path, dir|
      allow(File).to receive(:rename).and_raise(Errno::EACCES)

      described_class.write(path, 'whole payload', logger:)

      expect(File.binread(path)).to eq('whole payload')
      expect(temps_in(dir)).to be_empty
      expect(log_io.string).to include('rename refused')
    end
  end

  # The fallback is for the RENAME being refused. A temp write that fails has
  # nothing to fall back to, and retrying it straight at the target is the
  # non-atomic write this module exists to avoid - so it must propagate.
  it 'a temp write that fails propagates instead of writing the target' do
    with_target do |path, _dir|
      allow(File).to receive(:write).and_wrap_original do |original, target, *rest|
        raise Errno::ENOSPC, target if target.end_with?('.tmp')

        original.call(target, *rest)
      end

      expect { described_class.write(path, 'payload', logger:) }
        .to raise_error(Errno::ENOSPC)
      expect(File.file?(path)).to be(false)
      expect(log_io.string).to be_empty
    end
  end

  # The logger is optional so a caller with none still gets its file; `&.` is the
  # whole guarantee, and a nil logger must not turn a refused rename into a raise.
  it 'lands the payload even with no logger to warn' do
    with_target do |path, _dir|
      allow(File).to receive(:rename).and_raise(Errno::EACCES)

      described_class.write(path, 'whole payload')

      expect(File.binread(path)).to eq('whole payload')
    end
  end
end
