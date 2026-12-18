# frozen_string_literal: true

# The READ half of a resume, timed on its own (issue #652) so the file/JSON cost
# can be told apart from the process boot and the per-job Harness build that
# analysis/652/measure.sh measures end to end. It calls the harness' own locator,
# i.e. the same calls CLI#setup makes through SystemSaver#job_restores.
#
#   ruby analysis/652/make_fixture.rb tmp/scratch/652/read --jobs 8 --messages 2000
#   ruby analysis/652/measure_read.rb tmp/scratch/652/read <uuid>
$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require "session_locator"

dir, uuid = ARGV
if dir.nil? || uuid.nil?
  abort "usage: ruby analysis/652/measure_read.rb DIR UUID"
end

def timed
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  value = yield
  [(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000, value]
end

# The CLI's own order: settle the id first, then read through a locator that knows it.
bare      = SessionLocator.new(File.expand_path(dir))
resolve_ms, resolved = timed { bare.resolve_id(resume: uuid) }
locator   = SessionLocator.new(File.expand_path(dir), session_id: resolved)
system_ms, system = timed { locator.read_system }
restore_ms, restores = timed { locator.job_restores }
list_ms, list = timed { locator.list }

path = locator.find_session_file(resolved)
chain_messages = restores.sum { |r| Array(r.dig(:session, :messages)).size }
chain_bytes = restores.sum do |r|
  id = r[:id]
  [locator.job_session_file_path(id), locator.job_messages_file_path(id),
   locator.job_file_path(id), locator.job_replay_file_path(id)]
    .sum { |p| File.file?(p) ? File.size(p) : 0 }
end

puts format("resolve id      %8.1f ms", resolve_ms)
puts format("read system     %8.1f ms  (%d bytes, %d jobs indexed)",
            system_ms, File.size(path || locator.system_file_path),
            Array(system[:jobs]).size)
puts format("job_restores    %8.1f ms  (%d jobs, %d chain messages, %.1f MB on disk)",
            restore_ms, restores.size, chain_messages, chain_bytes / 1_048_576.0)
puts format("list sessions   %8.1f ms  (%d sessions found)", list_ms, list.size)
