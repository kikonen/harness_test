$LOAD_PATH.unshift "lib"
require "task"
require "queued_event"
require "job_registry"

TRACE = []

class Worker
  alias_method :orig_park_worker, :park_worker
  def park_worker
    TRACE << "park_worker(live=#{@turn_live}) tid=#{Thread.current.name.inspect}"
    orig_park_worker
  end
end

class EventQueue
  alias_method :orig_admit_next, :admit_next
  def admit_next(timeout: nil)
    ev = orig_admit_next(timeout: timeout)
    TRACE << "admit_next->#{ev&.kind.inspect} parked=#{@parked}"
    ev
  end
end

def scenario(label, &blk)
  TRACE.clear
  registry = JobRegistry.new
  main = registry.add_job(kind: :main)
  task = Worker.new(registry: registry, job: main) { sleep 5 }
  task.start
  blk.call(task)
  sleep 0.4
  puts "#{label}: parked=#{task.parked?} alive=#{task.alive?} thread_alive=#{task.thread&.alive?.inspect} trace=#{TRACE.inspect}"
end

scenario("empty block, abort(0.5)") do |t|
  t.instance_variable_set(:@block, ->(_x) { nil })
  t.abort(0.5)
end

scenario("live turn, abort(2)") do |t|
  200.times { break if t.job.running?; sleep 0.01 }
  t.abort(2)
end
