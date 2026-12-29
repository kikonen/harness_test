$LOAD_PATH.unshift File.expand_path("lib")
require "logger"
require "job_registry"
require "worker"
require "queued_event"

# Issue #716: what a control signal (:stop from Ctrl+C, :shutdown from the run's
# exit) does to a round that is blocked in a request - a pending dialog. Run from
# the repo root:
#
#   ruby analysis/716/repro.rb
#
# The signal is posted while the round is inside `Worker#request`, so the first
# place it meets worker code is that round's NEXT safe point
# (`Worker#service_block_events`, right after the reply pop). A shape-:none
# control event carries NO block by contract, so a sweep that claims it calls
# nil.call; and the claim removed it from the staged window, so the discard rule
# it carries never ran.
#
# A run on the pre-fix code prints the NoMethodError and, in the second
# scenario, a SECOND `:__request__` (the cancelled work running as a turn of its
# own). A clean run prints no error_ctrl at all, one request, and an empty
# window.

def new_job
  registry = JobRegistry.new(logger: Logger.new(File::NULL))
  [registry, registry.add_job(kind: :main)]
end

# Collect every event already on the outbox, waiting out the worker's own pace.
def drain(registry, settle: 0.6)
  events = []
  deadline = Time.now + settle
  while Time.now < deadline
    event = registry.poll(0.05)
    if event
      events << event
      deadline = Time.now + 0.2
    end
  end
  events
end

# 1. The direct shape: a staged control signal reaches the sweep.
%i[stop shutdown].each do |kind|
  registry, job = new_job
  job.attach_turn_engine(Object.new)
  harness = Object.new
  harness.define_singleton_method(:session_manager) { nil }
  job.event_queue.post(QueuedEvent.build(kind: kind, job_id: job.id))
  task = Worker.new(registry: registry, job: job,
                    logger: Logger.new(File::NULL)).prepare(turn_engine: harness)
  task.service_block_events
  errors = drain(registry).select { |e| e[:type] == :error_ctrl }
  puts "sweep over a staged :#{kind}"
  puts "  error_ctrl:   #{errors.map { |e| e[:content] }.inspect}"
  puts "  staged after: #{job.event_queue.pending_kinds.inspect}"
end

# 2. The reported trace: Ctrl+C while the turn waits on a dialog, with a submit
#    typed before it. The turn must abort and the work staged before the :stop
#    must be DISCARDED (the :stop rule); the loop keeps running.
registry, job = new_job
manager = Class.new do
  def run_prompt(*)
    Worker.current.request(:confirm, question: "Proceed?")
    :ok
  end
end.new
harness = Object.new
harness.define_singleton_method(:session_manager) { manager }
task = Worker.new(registry: registry, job: job,
                  logger: Logger.new(File::NULL)).prepare(turn_engine: harness)
task.submit_prompt("turn that opens a dialog")
task.start

200.times do
  break if job.awaiting?

  sleep 0.01
end
task.submit_prompt("work typed before Ctrl+C") # staged behind the live round
task.abort(2)

events = drain(registry)
types = events.map { |e| e[:type] }
puts "\nabort while a dialog is pending, one submit staged before it"
puts "  events:        #{types.inspect}"
puts "  error content: #{events.select { |e| e[:type] == :error_ctrl }.map { |e| e[:content] }.inspect}"
puts "  a cancelled work ran as a turn: #{types.count(:__request__) > 1}"
puts "  worker still polling:           #{task.alive?}"
staged = []
40.times do
  staged = job.event_queue.pending_kinds
  break if staged.empty?

  sleep 0.05
end
puts "  window after the loop's claim:  #{staged.inspect}"
task.stop(1)
