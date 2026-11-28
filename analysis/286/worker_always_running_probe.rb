# Issue #286 step 4: the worker thread runs for the job's whole life. This probe
# measures the three abort/stop cases the park model could not get right:
# abort on a live turn, abort on an idle worker, and the run's shutdown stop.
# Run from a fresh clone: ruby analysis/286/worker_always_running_probe.rb
$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require "task"
require "job_registry"
require "stringio"
require "ui/console"

def build(&block)
  registry = JobRegistry.new
  main = registry.add_job(kind: :main)
  task = Worker.new(registry: registry, job: main, &block)
  task.prepare(ui: UI::Console.new(stdout: StringIO.new, stdin: nil))
  task.start
  task
end

def drain(task)
  types = []
  100.times do
    m = task.poll(0.1)
    if m
      types << m[:type]
    elsif !types.empty?
      break
    end
  end
  types
end

live = build { sleep 5 }
thread = live.thread
200.times { break if live.job.running?; sleep 0.01 }
live.abort(2)
puts "abort live turn: alive=#{live.alive?} same_thread=#{live.thread.equal?(thread)} " \
     "outbox=#{drain(live).inspect} staged=#{live.event_queue.pending_kinds.inspect}"

idle = build { }
drain(idle)
idle.abort(0.5)
idle.abort(0.5)
puts "abort idle worker: alive=#{idle.alive?} staged=#{idle.event_queue.pending_kinds.inspect}"

idle2 = build { }
drain(idle2)
idle2.stop(1)
puts "shutdown stop: alive=#{idle2.alive?} thread=#{idle2.thread.inspect}"
