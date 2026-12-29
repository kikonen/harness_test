$LOAD_PATH.unshift File.expand_path("lib")
require "logger"
require "job_registry"
require "worker"
require "queued_event"

# Issue #673: how many times does one Worker#service_block_events sweep WRITE a
# job's chain, given N queued :save asks? Run from the repo root:
#
#   ruby analysis/673/measure.rb
#
# The :save asks the run posts (Job#request_save) are byte-identical QueuedEvent
# structs, and EventQueue#dispatch removes staged events with Array#delete -
# which drops every VALUE-equal element. So identical asks already collapse into
# one dispatch, and the sweep already performs one write. The asks of the third
# scenario are deliberately NOT equal (distinct correlation) to show what the
# sweep guarantees when the events do not happen to compare equal, and the last
# scenario shows where the write lands relative to a block event served beside it.
def sweep(post_asks: 0, distinct: false, with_compact: false)
  registry = JobRegistry.new(logger: Logger.new(File::NULL))
  job      = registry.add_job(kind: :main)
  job.attach_turn_engine(Object.new)

  hits    = { writes: 0, order: [] }
  manager = Object.new
  manager.define_singleton_method(:save_job_session) do
    hits[:writes] += 1
    hits[:order] << :save
  end
  harness = Object.new
  harness.define_singleton_method(:session_manager) { manager }

  post_asks.times do |i|
    if distinct
      job.event_queue.post(
        QueuedEvent.build(kind: :save, job_id: job.id, correlation: "beat#{i}"))
    else
      job.request_save
    end
  end
  if with_compact
    job.request_save
    job.event_queue.post(
      QueuedEvent.build(kind: :compact, job_id: job.id, block: -> { hits[:order] << :compact }))
  end

  task = Worker.new(registry: registry, job: job, logger: Logger.new(File::NULL))
  task.prepare(turn_engine: harness)
  task.service_block_events
  [hits[:writes], hits[:order], job.event_queue.staged_size]
end

[1, 3, 10].each do |n|
  writes, _order, staged = sweep(post_asks: n)
  puts "identical asks x#{n}:   writes=#{writes} staged_after=#{staged}"
end

[1, 3, 10].each do |n|
  writes, _order, staged = sweep(post_asks: n, distinct: true)
  puts "distinct asks x#{n}:    writes=#{writes} staged_after=#{staged}"
end

writes, order, staged = sweep(with_compact: true)
puts "ask + :compact sweep:   writes=#{writes} order=#{order.inspect} staged_after=#{staged}"
