# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'job_registry'
require 'system_settings'
require 'commands/replay_command'

# /replay (issue #458 / #286) reads the run RECORD through the registry and redraws
# it the way the startup replay does: one UI::Renderer#line per stored entry
# between two block rules. The spec records through the registry and asserts the
# lines that redraw produces - the record's own roles, not a flattened table.
RSpec.describe Commands::ReplayCommand do
  # The console carries the run's palette ('none': uncolored, so the assertions
  # stay about the lines and not about color). The command reads its render
  # posture off the settings, so it gets a real one - a palette the settings do
  # not carry would be a state no run can produce.
  def settings_for(**options)
    SystemSettings.from_options({ output_palette: 'none' }.merge(options))
  end

  def run(args, registry, settings: settings_for)
    io = StringIO.new
    described_class.new(registry:, file_list: nil, settings:,
                        ui: UI::Console.new(stdout: io,
                                            palette: UI::Palette.fetch('none'))).handle(args)
    io.string
  end

  def recorded_registry
    JobRegistry.new(max_saved: 30, logger: Logger.new(File::NULL)).tap do |registry|
      main = registry.add_job(kind: :main)
      registry.record_user_prompt('do the thing')
      registry.record_report_output(type: :response, origin: 'session_manager',
                                    content: 'working')
      registry.add_job(kind: :sub_agent, requested_by: main)
    end
  end

  # The startup replay's shape: blank, rule, header, entries, rule.
  def rule_lines(out)
    out.lines.map(&:chomp).count { |l| l == '-' * UI::Renderer::RULE_WIDTH }
  end

  describe 'the foreground job by default' do
    it 'redraws the recorded tail through the renderer between two rules' do
      out = run('', recorded_registry)

      expect(rule_lines(out)).to eq(2)
      expect(out).to include('Replay [job 0 main] FOREGROUND (main, pending): 2 of 2 recorded lines')
      # A :user record keeps its role label, exactly as the resume redraw shows it
      # (the renderer pads the label, so the match stops before the gap).
      expect(out).to include('user:')
      expect(out).to include('do the thing')
      expect(out).to include('working')
    end

    it 'shows the newest n lines and says how many it hid' do
      registry = recorded_registry
      5.times { |i| registry.record_report_output(type: :text, origin: 'c', content: "l#{i}") }

      out = run('3', registry)

      expect(out).to include('3 of 7 recorded lines')
      expect(out).not_to include('l0')
      expect(out).to include('l4')
    end

    it 'caps at the saved window the record holds' do
      registry = JobRegistry.new(max_saved: 4, logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)
      6.times { |i| registry.record_report_output(type: :text, origin: 'c', content: "l#{i}") }

      out = run('20', registry)

      expect(out).to include('4 of 4 recorded lines')
    end

    it 'reports an empty record instead of an empty block' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      expect(run('', registry)).to include('nothing recorded')
    end

    it 'says nothing to replay when there is no registry' do
      io = StringIO.new
      described_class.new(file_list: nil,
                          ui: UI::Console.new(stdout: io)).handle('')

      expect(io.string).to include('No registry')
    end

    it 'honours limit 0 as print nothing' do
      expect(run('0', recorded_registry)).to include('limit 0 prints nothing')
    end
  end

  describe 'one job or every job (issue #548)' do
    it 'reads a job that is not the foreground one' do
      registry = recorded_registry
      registry.foreground = registry.job(1).id
      # Recorded after the switch, so this line belongs to job 1's buffer.
      registry.record_user_prompt('background line')

      out = run('job 0', registry)

      expect(out).to include('Replay [job 0 main] (main, pending)')
      expect(out).to include("user:  do the thing")
      expect(out).not_to include('background line')
    end

    it 'labels each job when all is asked for' do
      registry = recorded_registry
      registry.record_user_prompt('sub line')
      out      = run('all', registry)

      expect(out).to include('Replay [job 0 main] FOREGROUND (main, pending)')
      expect(out).to include('Replay [job 1 sub_agent] (sub_agent, pending)')
      expect(out).to include("user:  sub line")
    end

    # issue #752: the count is the first bare number that is not the selector's
    # own argument, so it may sit on EITHER side of the selector. A trailing count
    # used to be dropped silently - "job 1 20" printed the default 10 and said
    # nothing about the 20 it had ignored.
    it 'counts a count given after the job id' do
      registry = recorded_registry
      5.times { |i| registry.record_report_output(type: :text, origin: 'c', content: "l#{i}") }

      out = run('job 0 3', registry)

      expect(out).to include('3 of 7 recorded lines')
      expect(out).not_to include('l0')
    end

    it 'counts a count given after all' do
      registry = recorded_registry
      5.times { |i| registry.record_report_output(type: :text, origin: 'c', content: "l#{i}") }

      out = run('all 3', registry)

      expect(out).to include('Replay [job 0 main] FOREGROUND (main, pending): 3 of 7 recorded lines')
      expect(out).to include('Replay [job 1 sub_agent]')
    end

    # A trimmed job is off the live roster, but its history record carries the
    # tail snapshotted at trim - /replay names it instead of claiming the run
    # keeps nothing (#755).
    it 'replays the tail kept at trim for a trimmed job' do
      registry = JobRegistry.new(
        tasks_kept: 1, max_saved: 10, logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      trimmed = registry.add_job(kind: :sub_agent, requested_by: main)
      registry.record_report_output(
        type: :response, origin: 'task', content: 'kept line', job: trimmed)
      trimmed.finish(nil)
      registry.add_job(kind: :command, requested_by: main).finish(nil)

      out = run("job #{trimmed.id}", registry)

      expect(out).to include("Replay [job #{trimmed.id} sub_agent]")
      expect(out).to include('tail kept at trim')
      expect(out).to include('kept line')
    end

    it 'still answers not-retained for an id the run never had' do
      out = run('job 42', recorded_registry)

      expect(out).to include('job 42 is not retained by this run')
    end

    # The token after `job` is the id and never the count: reading it as the count
    # would tail a different job than the one the user named.
    it 'reads the token after job as the id, not as the count' do
      registry = recorded_registry
      registry.foreground = registry.job(1).id
      registry.record_user_prompt('background line')

      out = run('job 1 20', registry)

      expect(out).to include('Replay [job 1 sub_agent] FOREGROUND')
      expect(out).to include('background line')
    end

    it 'reports an id the registry does not retain' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      expect(run('job 7', registry)).to include('job 7 is not retained')
    end
  end

  # A structured :list report is stored AS a structure (issue #146), so replaying
  # it redraws the report rather than a string of it.
  it 'redraws a recorded list report as a report' do
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main)
    registry.record_report_output(
      type: :list,
      origin: 'jobs',
      content: { title: 'Jobs (foreground marked *)', kind: :table,
                 columns: %i[job kind], items: [{ job: '#0', kind: 'main' }] })

    out = run('', registry)

    expect(out).to include('Jobs (foreground marked *)')
    # Laid out as a table: the header cells on one line and the data cells on
    # another. A run always has a palette, so kramdown draws it - the raw
    # markdown pipe fallback is a spec-only shape, not what a run shows.
    expect(out.lines.grep(/job.*kind/)).not_to be_empty
    expect(out.lines.grep(/#0.*main/)).not_to be_empty
  end

  # issue #784: the cap reaches the replay - the renderer draws the stored entry
  # through the same posture the console used, so a capped run replays capped
  # and a cap of 0 draws nothing (the entry itself stays in the record).
  describe 'the reasoning posture (issue #784)' do
    def plan_registry
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)
      registry.record_report_output(
        type: :plan, origin: 'task',
        content: (1..12).map { |i| "thinking line #{i}" }.join("\n"))
      registry
    end

    it 'caps each reasoning entry at the saved count' do
      settings = settings_for(reasoning_lines: 4)

      out = run('', plan_registry, settings: settings)

      expect(out).to include('reasoning lines omitted')
      expect(out).to include('thinking line 1')
      expect(out).to include('thinking line 12')
      expect(out).not_to include('thinking line 7')
    end

    it 'draws no reasoning at a cap of 0, and keeps the block shape' do
      settings = settings_for(reasoning_lines: 0)

      out = run('', plan_registry, settings: settings)

      expect(out).not_to include('plan:')
      expect(out).not_to include('thinking line')
      expect(out).to include('1 of 1 recorded lines')
      expect(rule_lines(out)).to eq(2)
    end

    it 'draws the entry in full with no cap (the default)' do
      out = run('', plan_registry)

      expect(out).to include('thinking line 1')
      expect(out).to include('thinking line 12')
      expect(out).not_to include('reasoning lines omitted')
    end
  end
end
