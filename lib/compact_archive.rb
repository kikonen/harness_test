# frozen_string_literal: true

require "json"
require "fileutils"

require_relative "session_locator"

# Where a compaction parks the chain it drops from the session (issue #611): one
# JSON file per compaction under the job's dir, pruned to a newest window. The
# model reaches these with the shell, never the file tools (.harness/ is state).
# Design: doc/compaction_traces_design.md.
class CompactArchive
  # How many pre-compaction traces one job keeps (issue #611 disk growth). The
  # window is enforced at compaction, the only moment a trace is written; 0 or a
  # negative value disables it (the dir then grows for the life of the session).
  DEFAULT_KEEP = 10

  DIR    = "compacts"
  PREFIX = "compact"

  def initialize(locator, job_id: 0, keep: DEFAULT_KEEP)
    @locator = locator
    @job_id  = job_id
    @keep    = keep.to_i
  end

  attr_reader :job_id

  # Write the messages that are leaving the chain and return the working-dir-
  # relative path. The sequence is the next integer in this dir, so a resumed
  # run keeps appending instead of clobbering an earlier trace.
  def write(messages)
    dir = dir_path
    FileUtils.mkdir_p(dir)
    path = File.join(dir, "#{PREFIX}-#{next_seq}.json")
    File.write(path, JSON.generate(messages))
    @locator.relative_path(path)
  end

  # Drop this job's oldest trace files, keeping the newest +@keep+ (issue #611).
  # Ordered by the sequence number in the name - mtime ties within a fast run and
  # a resumed run appends to the same dir, so the number is the only reliable
  # order. Returns the paths removed.
  def prune
    dir = dir_path
    return [] unless File.directory?(dir)
    return [] if @keep <= 0

    entries = Dir.glob(File.join(dir, "#{PREFIX}-*.json")).filter_map do |path|
      seq = File.basename(path)[/-(\d+)\.json\z/, 1]
      seq && [path, seq.to_i]
    end
    return [] if entries.size <= @keep

    oldest = entries.sort_by { |_path, seq| seq }.first(entries.size - @keep)
    removed = oldest.map(&:first)
    removed.each { |path| FileUtils.rm_f(path) }
    removed
  rescue SystemCallError
    # A failed prune must not break the compaction that triggered it; the dir
    # simply keeps growing until the next prune.
    []
  end

  private

  def dir_path
    File.join(@locator.job_dir(@job_id), DIR)
  end

  # The next sequence number: one past the highest already filed here (1 when the
  # dir is empty), so writes never collide and a resume keeps appending.
  def next_seq
    Dir.glob(File.join(dir_path, "#{PREFIX}-*.json")).filter_map do |path|
      File.basename(path)[/-(\d+)\.json\z/, 1]
    end.map(&:to_i).max.to_i + 1
  end
end
