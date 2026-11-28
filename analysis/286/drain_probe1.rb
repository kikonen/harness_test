$LOAD_PATH.unshift "lib"
require "main_loop"
require "job_registry"
require "queued_event"
require "ui/console"
require "input_path"
require "stringio"

registry = JobRegistry.new
registry.add_job(kind: :main)
ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
commands = Object.new
commands.define_singleton_method(:report_turn_error) { |_j, _e| }
loop_ = MainLoop.new(registry:, ui:, commands:, input_path: InputPath.new(ui:))

job = loop_.begin_turn(
  QueuedEvent.build(kind: :compact, job_id: 0, block: -> {
    Worker.current.push_event(type: :text, origin: :task, content: "late")
    Worker.current.push_event(type: :text, origin: :task, content: "done-side")
  }))

slot = []
200.times do |i|
  q = job.worker&.event_queue
  puts "tick #{i}: finished=#{loop_.drain_finished?(job)} status=#{job.status} " \
       "staged=#{q&.pending_kinds.inspect} inbox_empty=#{q&.inbox_empty?} " \
       "worker_alive=#{job.worker&.alive?} outbox_empty=#{loop_.registry.queue_empty?}"
  break if loop_.drain_finished?(job)
  loop_.drain_tick(job, slot)
end
puts "stdout=#{ui.stdout.string.inspect}"
