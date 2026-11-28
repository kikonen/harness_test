$LOAD_PATH.unshift File.expand_path("lib")
require "logger"
require "main_loop"
require "job_registry"
require "input_path"
require "ui/console"
require "ui/editor"
require "stringio"

registry = JobRegistry.new
registry.add_job(kind: :main)
ui = UI::Console.new(stdout: StringIO.new, stdin: StringIO.new)
commands = Object.new
def commands.exiting? = false
def commands.report_turn_error(*) = nil
input_path = InputPath.new(ui:)
reads = 0
alive_midrun = nil
loop_ = MainLoop.new(registry:, ui:, commands:, input_path:, modeline: nil)
commands.define_singleton_method(:handle) do |_text|
  loop_.worker.submit_block(kind: :compact, block: -> { raise Interrupt })
  registry.foreground_job.mark_running
  registry.foreground_job
end
allow_read = lambda do
  reads += 1
  if reads == 2
    # After the first aborted turn's drain, before the next read: is the worker alive?
    alive_midrun = registry.foreground_job.worker.alive?
  end
  return UI::Editor::EDITOR_RESULT.new(nil, :eof) if reads > 2

  UI::Editor::EDITOR_RESULT.new("go", :submitted)
end
input_path.define_singleton_method(:read) { |**kw| allow_read.call }
loop_.run(trap_int: false)
puts "alive_midrun=#{alive_midrun} after_run_alive=#{registry.foreground_job.worker.alive?} finished=#{registry.foreground_job.finished?}"
