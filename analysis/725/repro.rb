# Issue #725 repro: mid-run saves persist only a job's CHAIN half, so a fatal crash
# leaves the SYSTEM half (system.json's index, job.json, replay.json) as of the last
# exit save or /save - and the next run's prune then deletes what the crash left.
#
# Runs from a fresh clone, touches nothing outside a temp dir:
#   ruby analysis/725/repro.rb
require "json"
require "logger"
require "tmpdir"

require_relative "../../lib/job_registry"
require_relative "../../lib/session_locator"
require_relative "../../lib/session"
require_relative "../../lib/system_saver"
require_relative "../../lib/system_settings"
require_relative "../../lib/file_list"
require_relative "../../lib/ui/palette"

LOGGER   = Logger.new(File::NULL)
RUN_ID   = "72572572-0000-0000-0000-000000000000"
SETTINGS = SystemSettings.from_options({})

def harness_for(dir)
  session = Session.new("system prompt", file_cache: SessionFileCache.new)
  session.add_user("foreground chain")
  file_list = FileList.new([], workdir: dir, logger: LOGGER)
  # Job#attach_turn_engine reaches this job through its session manager.
  manager = Object.new
  manager.define_singleton_method(:owner_job=) { |_job| nil }
  Object.new.tap do |h|
    h.define_singleton_method(:session) { session }
    h.define_singleton_method(:file_list) { file_list }
    h.define_singleton_method(:session_manager) { manager }
    h.define_singleton_method(:mcp_connected_summary) { [] }
  end
end

# What SessionManager#write_own_job_session leaves for a job: chain + metadata,
# and nothing in the index.
def chain_only_save(locator, job_id, content)
  FileUtils.mkdir_p(locator.job_dir(job_id))
  File.write(locator.job_messages_file_path(job_id),
             JSON.generate([{ role: "user", content: }]))
  File.write(locator.job_session_file_path(job_id), JSON.generate({ version: 1 }))
end

def job_dirs(dir, locator)
  Dir.glob(File.join(locator.job_dir(""), "*")).select { |d| File.directory?(d) }
     .map { |d| File.basename(d).to_i }.sort
end

def restore_ids(locator)
  SystemSaver.new(locator, JobRegistry.new(logger: LOGGER), settings: SETTINGS, logger: LOGGER)
             .job_restores.map { |r| r[:id] }
end

failures = []
check = lambda do |label, actual, expected|
  ok = actual == expected
  failures << label unless ok
  puts format("%-58s %-12s %s", label, actual.inspect, ok ? "ok" : "expected #{expected.inspect}")
end

Dir.mktmpdir do |dir|
  locator  = SessionLocator.new(dir, session_id: RUN_ID)
  registry = JobRegistry.new(logger: LOGGER)
  main     = registry.add_job(kind: :main)
  main.attach_turn_engine(harness_for(dir))

  # The last full save the run ever made (an exit save or a /save).
  chain_only_save(locator, main.id, "foreground chain")
  # Every job's own auto-save writes that chain half; only this write names jobs.
  SystemSaver.new(locator, registry, settings: SETTINGS, logger: LOGGER).write_system_files(
    main.turn_engine.session.to_h(main.turn_engine.file_list, chain: false)
  )

  # Then the run starts a job and only its own auto-save reaches it.
  child = registry.add_job(kind: :command, requested_by: main)
  chain_only_save(locator, child.id, "child chain")

  puts "\na run killed here (no exit save), on disk:"
  check.call("chain dirs on disk",             job_dirs(dir, locator), [0, 1])
  check.call("index in system.json",           locator.read_system[:jobs].map { |e| e[:id] }, [0])
  check.call("what a resume rebuilds",         restore_ids(locator), [0])

  # The next run's save prunes what the stale index does not name: the crashed
  # run's chain for job 1 is gone, not merely unlisted.
  SystemSaver.new(locator, JobRegistry.new(logger: LOGGER), settings: SETTINGS, logger: LOGGER).prune_stale_job_dirs
  check.call("chain dirs after the next prune", job_dirs(dir, locator), [0])

  # With the heartbeat's system-half write the same crash leaves job 1 named, so
  # the resume rebuilds it from the chain its own writer saved.
  locator2  = SessionLocator.new(dir, session_id: RUN_ID)
  registry2 = JobRegistry.new(logger: LOGGER)
  main2     = registry2.add_job(kind: :main)
  main2.attach_turn_engine(harness_for(dir))
  chain_only_save(locator2, main2.id, "foreground chain")
  child2    = registry2.add_job(kind: :command, requested_by: main2)
  chain_only_save(locator2, child2.id, "child chain")
  SystemSaver.new(locator2, registry2, settings: SETTINGS, logger: LOGGER).save_system_half

  puts "\nthe same crash with the save heartbeat writing the system half:"
  check.call("index in system.json",            locator2.read_system[:jobs].map { |e| e[:id] }, [0, 1])
  check.call("what a resume rebuilds",          restore_ids(locator2), [0, 1])
  check.call("job 1 record file exists",        File.file?(locator2.job_file_path(1)), true)
  restored = SystemSaver.new(locator2, JobRegistry.new(logger: LOGGER), settings: SETTINGS, logger: LOGGER).job_restores
  check.call("job 1 chain content",
             restored.last[:session][:messages].first[:content], "child chain")
end

puts failures.empty? ? "\nPASS: #725 shape as described" : "\nFAIL: #{failures.join(", ")}"
exit(failures.empty? ? 0 : 1)
