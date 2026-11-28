$LOAD_PATH.unshift "lib"
require "task"
require "queued_event"
require "job_registry"

def outbox(task)
  ev = []
  loop { m = task.poll(0); break unless m; ev << m[:type] }
  ev
end

def variant(label, &body)
  registry = JobRegistry.new
  main = registry.add_job(kind: :main)
  task = Worker.new(registry: registry, job: main) { sleep 5 }
  task.start
  200.times do
    break if task.event_queue.staged_empty?
    sleep 0.01
  end
  t = task.thread
  body.call(task, t)
  sleep 1.0
  puts "#{label}: alive?=#{t.alive?} outbox=#{outbox(task).inspect}"
end

variant("A post + helper raise") do |task, t|
  task.event_queue.post(QueuedEvent.build(kind: :stop, job_id: task.job.id))
  Thread.new { t.raise(Worker::StopSignal) rescue Worker::StopSignal }
end

variant("B post + helper raise + deadline wait") do |task, t|
  task.event_queue.post(QueuedEvent.build(kind: :stop, job_id: task.job.id))
  Thread.new { t.raise(Worker::StopSignal) rescue Worker::StopSignal }
  deadline = Time.now + 2
  until task.instance_variable_get(:@turn_done) || !t.alive?
    break if Time.now >= deadline
    sleep 0.01
  end
end

variant("C post + helper raise + wait + kill") do |task, t|
  task.event_queue.post(QueuedEvent.build(kind: :stop, job_id: task.job.id))
  Thread.new { t.raise(Worker::StopSignal) rescue Worker::StopSignal }
  deadline = Time.now + 2
  until task.instance_variable_get(:@turn_done) || !t.alive?
    break if Time.now >= deadline
    sleep 0.01
  end
  t.kill if t.alive?
end
