$LOAD_PATH.unshift File.expand_path("lib")
require "logger"
require "main_loop"
require "job_registry"
require "input_path"
require "ui/console"
require "ui/editor"
require "stringio"

class FakeEditor < UI::Editor
  def initialize(text) = @text = text
  def read_multiline(**) = UI::Editor::EDITOR_RESULT.new(@text, :submitted, nil)
end
class Stdin
  def input_pending? = true
end

harness = Class.new do
  attr_reader :notes
  def initialize = @notes = []
  def user_note_text=(t)
    @notes << t
    puts "SET #{t.inspect} from:\n#{caller.first(4).join("\n")}"
  end
end.new

registry = JobRegistry.new
job = registry.add_job(kind: :main)
ui = UI::Console.new(stdout: StringIO.new, stdin: Stdin.new)
path = InputPath.new(ui: ui, editor: FakeEditor.new('note A'))
commands = Object.new
def commands.run_mid_turn(*) = nil
worker = registry.worker_for(job, ui:)
worker.turn_engine = harness
loop_ = MainLoop.new(registry:, ui:, commands:, input_path: path, modeline: nil)
loop_.poll_for_note
sleep 0.4
puts "final notes=#{harness.notes.inspect}"
