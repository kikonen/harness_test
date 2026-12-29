# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'job_registry'
require 'turn_engine'
require 'turn_engine_factory'
require 'system_settings'
require 'session_locator'
require 'commands/jobs_command'

# /jobs (issue #286): the registry owns the flat list, so the command reports it
# as DATA through UI::Renderer - the row shape is the renderer's, and the switch
# goes through the registry's own guard.
# /jobs add (issue #548): the command builds the agent through the run's
# TurnEngineFactory - the same call the CLI used for the main turn, with only
# `kind` changed - and never assembles a TurnEngine itself.
# NAME_RUN_ID: a top-level constant is global across the suite, and
# turn_engine_factory_spec.rb defines its own SESSION_ID with the same value.
NAME_RUN_ID = 'aaaaaaaa-0000-0000-0000-000000000000'
STATS_RUN_ID = 'eeeeeeee-0000-0000-0000-000000000000'

RSpec.describe Commands::JobsCommand do
  def run(args, registry)
    io = StringIO.new
    described_class.new(registry:, file_list: nil,
                        ui: UI::Console.new(stdout: io)).handle(args)
    io.string
  end

  def split_row(line)
    line.strip.sub(/\A\|/, '').sub(/\|\z/, '').split(/\s*\|\s*/).map(&:strip)
  end

  def data_rows(out)
    out.lines.map(&:chomp)
       .select { |l| l.start_with?('|') }
       .reject { |l| l.match?(/\A\| [-| ]+\|\z/) }
       .reject { |l| split_row(l)[0] == 'mark' }
  end

  # The history table's rows. #data_rows drops the LIVE header by its `mark` cell;
  # the history header reads `job`, so these are picked by the id cell instead.
  def history_rows(out)
    data_rows(out).map { |l| split_row(l) }.select { |r| r[0].to_s.match?(/\A#\d+\z/) }
  end

  describe 'the flat-list report' do
    it 'lists every retained job and marks the foreground one' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      registry.add_job(kind: :command, requested_by: main)

      out = run('', registry)
      rows = data_rows(out).map { |l| split_row(l)[0, 5] }

      expect(rows).to eq([['*', '#0', 'main', '-', 'pending'], ['', '#1', 'command', '#0', 'pending']])
    end

    # The nesting depth rides in the last column: the run's main job is 0, its
    # child 1, the grandchild 2 - so a sub-tree's shape is readable off the
    # roster. depth_of is pinned in job_registry_spec; this pins the wiring.
    it 'shows each job its nesting depth (main 0, child 1, grandchild 2)' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: main)
      registry.add_job(kind: :sub_agent, requested_by: child)

      rows = data_rows(run('', registry)).map { |l| split_row(l) }

      expect(rows.map(&:last)).to eq(%w[0 1 2])
    end

    # issue #752: the table names the ids; the note under it names the command
    # that reaches a job's own recorded lines. It prints with NOTHING finished
    # too, so the pointer is there on every roster, not only a long one.
    it "names the command that reaches a job's own recorded lines" do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      out = run('', registry)

      expect(out).to include("each job's own recorded lines: /replay job <id>")
      expect(out).not_to include('in history')
    end

    # Finished jobs stay retained (switch/delete/save still find them) but render
    # as a compact History section, never as live roster rows (issue #618).
    it 'shows only a history count on /jobs; /jobs history lists the finished jobs' do
      registry = JobRegistry.new(tasks_kept: 10, logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      done = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      done.finish(nil)

      out = run('', registry)
      expect(out).to include('Jobs - live (foreground marked *)')
      expect(out).to include('1 finished job(s) in history')
      # the live table lists only the foreground job, never the finished one
      live_chunk = out.split('in history').first
      expect(live_chunk).to include('#0')
      expect(live_chunk).not_to include('#1')

      hist = run('history', registry)
      expect(hist).to include('Job history')
      expect(hist).to include('#1')
    end

    # A finished job trimmed PAST the cap leaves @jobs but survives as a history
    # record, so /jobs history still names it (issue #618).
    it 'lists a finished job trimmed past the cap under /jobs history' do
      registry = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      fg = registry.add_job(kind: :command)
      older = registry.add_job(kind: :command, requested_by: fg)
      older.finish(nil)
      registry.add_job(kind: :command, requested_by: fg).finish(nil)

      expect(registry.job(older.id)).to be_nil
      expect(registry.history.map(&:id)).to eq([older.id])

      out = run('history', registry)
      expect(out).to include("##{older.id}")
      expect(out).to include('command')
      expect(out).to include('finished (trimmed)')
    end

    # The history table names the mission for BOTH halves: a job still retained
    # reads it off the job, a trimmed one off the record its trim captured.
    it 'names the mission in history for a kept job and a trimmed one' do
      registry = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      fg = registry.add_job(kind: :command)
      trimmed = registry.add_job(
        kind: :sub_agent, requested_by: fg, mission: 'the trimmed ask')
      trimmed.finish(nil)
      kept = registry.add_job(
        kind: :sub_agent, requested_by: fg, mission: 'the kept ask')
      kept.finish(nil)

      rows = history_rows(run('history', registry))
      mission = ->(id) { rows.find { |r| r[0] == "##{id}" }[4] }

      # The oldest finished job is the one the cap trims; the newest stays.
      expect(registry.job(trimmed.id)).to be_nil
      expect(registry.job(kept.id)).not_to be_nil
      expect(mission.(trimmed.id)).to eq('the trimmed ask')
      expect(mission.(kept.id)).to eq('the kept ask')
    end

    # The live roster is never empty: the run's main job (#0) is always present
    # and never finished while the session is live, so /jobs always lists at least
    # it. The old "no live jobs" placeholder covered an unreachable state; the real
    # guarantee is that #delete refuses to remove the main job (see /jobs delete).
    it 'always lists the main job, so the live roster is never empty' do
      registry = JobRegistry.new(tasks_kept: 10, logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)
      registry.add_job(kind: :sub_agent, requested_by: registry.job(0), launch: :spawn)
        .finish(nil)

      rows = data_rows(run('', registry)).map { |l| split_row(l)[0, 3] }

      expect(rows).to eq([['*', '#0', 'main']])
    end

    # A foreground job's own turn :done ends its TURN, not the job, so after the
    # run's main job finishes a turn /jobs STILL lists it. It was vanishing from
    # the live roster the moment its turn ended (the same closes_on_done? path
    # that closes a one-off), once a sub-agent had run alongside it. (issue #633)
    it 'still lists the main job after its own turn :done' do
      registry = JobRegistry.new(tasks_kept: 10, logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      child = registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      child.mark_running
      # The child answers (delivered to main, stays open); then main's turn ends.
      registry.record({ type: :done, job: child.id, result: 'findings', round: :task })
      registry.record({ type: :done, job: main.id, result: 'reply', round: :submit })

      expect(main.finished?).to be false
      rows = data_rows(run('', registry)).map { |l| split_row(l)[0, 3] }
      expect(rows).to eq([['*', '#0', 'main'], ['', '#1', 'sub_agent']])
    end

    it 'marks the job the foreground now points at' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      other = registry.add_job(kind: :command, requested_by: main)
      registry.foreground = other.id

      rows = data_rows(run('', registry)).map { |l| split_row(l)[0, 5] }

      expect(rows).to eq([['', '#0', 'main', '-', 'pending'], ['*', '#1', 'command', '#0', 'pending']])
    end

    it 'reports the help usage for a bare switch (no id given)' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      expect(run('switch', registry)).to include('jobs switch <id>')
    end

    # The roster reads AgentStats off every job's engine. A real TurnEngine always
    # carries the cells' sources; the double does too (#884 - the readers call
    # them straight through, a nil engine aside).
    def roster_turn_engine
      double('turn engine',
             session: double('session', pending?: true, context_used: nil),
             model_config: double('model_config', active_profile_name: nil, num_ctx: 0),
             session_manager: double('session_manager',
                                     param_overrides: double('param_overrides',
                                                             reasoning_effort_display: nil)))
    end

    # issue #742: an idle job whose chain ends unanswered is the one /retry
    # heals, and a bare "pending" reads the same as a healthy idle job - the
    # status cell says so, so the roster names the retryable jobs.
    it 'marks an idle job with an unanswered chain as retryable' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      turn_engine = roster_turn_engine
      registry.add_job(kind: :main, turn_engine:)

      rows = data_rows(run('', registry)).map { |l| split_row(l)[0, 5] }

      expect(rows).to eq([['*', '#0', 'main', '-', 'pending (retry)']])
    end

    # A mid-round job is not retryable even while its chain ends unanswered:
    # its in-flight request commits or fails the chain, and /retry skips it.
    it 'leaves a mid-round job reading running with an unanswered chain' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      turn_engine = roster_turn_engine
      job = registry.add_job(kind: :main, turn_engine:)
      job.mark_running

      rows = data_rows(run('', registry)).map { |l| split_row(l)[0, 5] }

      expect(rows).to eq([['*', '#0', 'main', '-', 'running']])
    end

    # issue #746: the now column reads the head the job's events already
    # leave behind - the latest :spinner_detail message the buffer holds -
    # but only while a round is live (issue #783).
    it 'shows each job its latest spinner status' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      main.mark_running
      main.buffer.put(
        type: :spinner_detail, origin: :worker,
        content: { message: "Running a job" })

      rows = data_rows(run('', registry)).map { |l| split_row(l)[0, 6] }

      expect(rows).to eq([['*', '#0', 'main', '-', 'running', 'Running a job']])
    end

    # issue #783: a job with no live round shows "-", not its last round's
    # announcement - the head is history once the turn ends.
    it 'shows an idle job no last-done status' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      main.buffer.put(
        type: :spinner_detail, origin: :worker,
        content: { message: "Sending (strata / openai)" })

      rows = data_rows(run('', registry)).map { |l| split_row(l)[0, 6] }

      expect(rows).to eq([['*', '#0', 'main', '-', 'pending', '-']])
    end

    # A long status keeps the table one row per job: the first line only,
    # head-cut with "..." at the cell width.
    it 'clips a long status to the first line within the cell width' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      main.mark_running
      main.buffer.put(
        type: :spinner_detail, origin: :worker,
        content: { message: "cd .worktrees/feature-746 and bundle exec rspec " \
                            "spec/lib/commands/jobs_command_spec.rb\nsecond line" })

      rows = data_rows(run('', registry)).map { |l| split_row(l)[0, 6] }

      expect(rows.first[5].length).to eq(36)
      expect(rows.first[5]).to end_with('...')
    end

    # The mission column: the instruction that started the job. It rides on the
    # job itself, so the roster names a peer's task after the tool-call that
    # carried it has been compacted away.
    it 'shows the instruction that started each job' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn,
                       mission: 'find the parser in lib/x.rb')

      rows = data_rows(run('', registry)).map { |l| split_row(l)[0, 7] }

      expect(rows.map(&:last)).to eq(['-', 'find the parser in lib/x.rb'])
    end

    # A long task statement is head-cut at the cell width, like the now cell.
    it 'clips a long mission to the cell width' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      registry.add_job(kind: :sub_agent, requested_by: main, launch: :spawn,
                       mission: 'x' * 120)

      rows = data_rows(run('', registry)).map { |l| split_row(l) }

      expect(rows.last[6].length).to eq(36)
      expect(rows.last[6]).to end_with('...')
    end
  end

  # The per-job stats: model profile, reasoning effort and context use, read
  # from each job's OWN agent (per-TurnEngine ModelConfig / ParamOverrides), so a
  # peer on a different profile shows its own values - exactly the reasoning=off
  # main vs reasoning=low sibling the owner saw behaving differently.
  describe 'the per-job stats columns' do
    before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

    def stats_run
      workdir  = Dir.mktmpdir('jobs-stats-spec')
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      factory  = TurnEngineFactory.new(
        registry:,
        locator: SessionLocator.new(workdir, session_id: STATS_RUN_ID),
        settings: SystemSettings.from_options({}),
        file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
        system_saver: nil,
        logger: Logger.new(File::NULL))
      main = factory.add_turn_engine_job(kind: :main)
      [registry, main, workdir]
    end

    it 'shows model, reasoning effort and ctx for a job that has run' do
      registry, main, workdir = stats_run
      main.turn_engine.model_config.active_profile_name = 'qwen-low'
      main.turn_engine.model_config.num_ctx = 4096
      main.turn_engine.session_manager.param_overrides.set(:reasoning_effort, 'low')
      main.turn_engine.session.record_stats(usage: { prompt_tokens: 100, completion_tokens: 20, total_tokens: 120 })

      io = StringIO.new
      described_class.new(registry:, file_list: nil, ui: UI::Console.new(stdout: io)).handle('')

      row = data_rows(io.string).map { |l| split_row(l) }.first
      expect(row).to eq(
        ['*', '#0', 'main', '-', 'pending', '-', '-', 'qwen-low', 'low', '100/4096', '0'])
      FileUtils.remove_entry(workdir)
    end

    # A job whose agent has run no turn yet has no context to report - blank, not
    # a fabricated zero (the model/effort are still known).
    it 'leaves ctx blank for a job that has not run yet' do
      registry, main, workdir = stats_run
      main.turn_engine.model_config.active_profile_name = 'plain'

      io = StringIO.new
      described_class.new(registry:, file_list: nil, ui: UI::Console.new(stdout: io)).handle('')

      # The leading cells (mark, job, kind, parent, status, now, mission) plus
      # the known model profile; the effort and the blank ctx cell are trimmed
      # and not checked.
      row = data_rows(io.string).map { |l| split_row(l)[0, 8] }.first
      expect(row).to eq(['*', '#0', 'main', '-', 'pending', '-', '-', 'plain'])
      FileUtils.remove_entry(workdir)
    end
    # The closed-peer regression (issue #618): a peer the parent closed (the drain
    # does finish + stop_worker) stays on @jobs under the cap WITH its engine
    # kept, so /jobs history reads its model/reasoning - the latest closed entry
    # is not a row of blank cells.
    it 'shows a closed peer its model and reasoning in history, not blank' do
      workdir  = Dir.mktmpdir('jobs-closed-history')
      registry = JobRegistry.new(tasks_kept: 10, logger: Logger.new(File::NULL))
      factory  = TurnEngineFactory.new(
        registry:,
        locator: SessionLocator.new(workdir, session_id: STATS_RUN_ID),
        settings: SystemSettings.from_options({}),
        file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
        system_saver: nil,
        logger: Logger.new(File::NULL))
      main  = factory.add_turn_engine_job(kind: :main)
      child = factory.add_turn_engine_job(kind: :sub_agent, requested_by: main, launch: :spawn)
      child.turn_engine.model_config.active_profile_name = 'closed-model'
      child.turn_engine.session_manager.param_overrides.set(:reasoning_effort, 'low')
      # Close it exactly as agent.close does on the main drain: finish, then stop
      # the worker (NOT retire) - the engine stays for the history read.
      child.finish(nil)
      child.stop_worker

      io = StringIO.new
      described_class.new(registry:, file_list: nil,
                          ui: UI::Console.new(stdout: io)).handle('history')

      row = data_rows(io.string).map { |l| split_row(l) }.find { |r| r[0] == "##{child.id}" }
      expect(row).not_to be_nil
      expect(row).to include('closed-model')
      expect(row).to include('low')
      # the parent reference rides into the history row too (main is #0)
      expect(row).to include('#0')
      FileUtils.remove_entry(workdir)
    end

  end

  describe 'switching the foreground job' do
    it 'moves the foreground to a retained id' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      other = registry.add_job(kind: :command, requested_by: main)

      out = run("switch #{other.id}", registry)

      expect(registry.foreground).to eq(other.id)
      expect(out).to include('foreground job is now #1')
    end

    # The list is a read of registry state the main thread owns, so it works
    # while a turn is live (the owner watches job state mid-turn).
    it 'lists jobs while a turn is live' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      registry.add_job(kind: :sub_agent, requested_by: main).mark_running
      io = StringIO.new
      command = described_class.new(registry:, file_list: nil, ui: UI::Console.new(stdout: io))

      command.handle('')

      expect(io.string).to include('Jobs - live (foreground marked *)')
    end

    # A dropped job has no buffer to show, so the registry's guard is what the
    # command reports - the command never mutates state by itself.
    it 'reports the registry error for an id it does not retain' do
      registry = JobRegistry.new(tasks_kept: 1, logger: Logger.new(File::NULL))
      fg = registry.add_job(kind: :command)
      dropped = registry.add_job(kind: :command, requested_by: fg)
      dropped.finish
      # The trim only fires once a second finished job fills the kept slot.
      registry.add_job(kind: :command, requested_by: fg).finish

      out = run("switch #{dropped.id}", registry)

      expect(registry.foreground).to eq(fg.id)
      expect(out).to include('not retained')
    end

  end

  # /jobs add (issue #548): the command builds the agent through the run's
  # TurnEngineFactory - the same call the CLI used for the main turn, with only
  # `kind` changed - and never assembles a TurnEngine itself.
  describe '/jobs add' do
    before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

    # The harness sandbox's own tree as workdir: the harness's real
    # Gemfile/Gemfile.lock are there, so a TurnEngine built over it reaches the
    # same sandbox state a real run of this project has.
    # Nothing is written here: no save runs, and the sandbox Gemfile is gitignored.
    def add_run(extra = {})
      workdir   = File.expand_path(File.join(__dir__, '../../..'))
      registry  = JobRegistry.new(logger: Logger.new(File::NULL))
      factory   = TurnEngineFactory.new(
        registry:,
        locator: SessionLocator.new(workdir, session_id: NAME_RUN_ID),
        settings: SystemSettings.from_options({}),
        file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
        system_saver: SystemSaver.new(SessionLocator.new(workdir, session_id: NAME_RUN_ID), registry, settings: SystemSettings.from_options({}), logger: Logger.new(File::NULL)),
        logger: Logger.new(File::NULL))
      main = factory.add_turn_engine_job(kind: :main)
      io = StringIO.new
      command = described_class.new(
        registry:, file_list: nil, ui: UI::Console.new(stdout: io),
        turn_engine_factory: factory,
        locator: SessionLocator.new(workdir, session_id: NAME_RUN_ID), **extra)
      [command, io, registry, main]
    end

    it 'adds a real TurnEngine-backed job and makes it foreground' do
      command, io, registry, main = add_run
      command.handle('add')

      added = registry.job(1)
      expect(added.kind).to eq(:sub_agent)
      expect(added.turn_engine).to be_a(TurnEngine)
      expect(added.turn_engine).not_to be(main.turn_engine)
      expect(added.turn_engine.session_manager.job_id).to eq(1)
      expect(registry.foreground).to eq(1)
      expect(added.requested_by).to be(main)
      expect(io.string).to include('job #1 (sub_agent) added')
      rows = data_rows(io.string).map { |l| split_row(l)[0, 5] }
      expect(rows).to eq([['', '#0', 'main', '-', 'pending'],
                          ['*', '#1', 'sub_agent', '#0', 'pending']])
    end

    # A sub-agent added by hand sits under the nesting cap (depth 1 < the default
    # max_spawn_depth 3), so it IS given the agent.* launchers and the run's
    # JobRegistry - a peer may start peers of its own (issue #631). At the cap it
    # would be offered neither (see turn_engine_factory_spec).
    it 'gives an added sub-agent the job-spawning tools (it sits under the cap)' do
      command, _io, registry, _main = add_run
      command.handle('add')

      expect(registry.job(1).turn_engine.tool_registry.get('agent.explore')).not_to be_nil
    end

    # The record must land in the NEW job's own buffer (the one a resume redraws
    # for that job), not in the main job's buffer that happened to be foreground
    # before the switch.
    it 'records a prompt given with add into the new job buffer' do
      command, _io, registry, _main = add_run
      command.handle('add sub_agent do the thing')

      expect(registry.job(1).buffer.tail.map(&:content))
        .to include('sub_agent do the thing')
      expect(registry.job(0).buffer.tail.map(&:content))
        .not_to include('sub_agent do the thing')
    end
    # 'sub_agent' is the form word, so it is consumed rather than remembered:
    # switching to the new job records that very submit line into its buffer, and
    # a kept word would store the usage twice.
    it 'consumes the kind word instead of recording it as the prompt' do
      command, _io, registry, _main = add_run
      command.handle('add sub_agent')

      expect(registry.job(1).buffer.tail.map(&:content))
        .not_to include('sub_agent')
    end

    # The command is mid-turn-safe, but `add` builds an engine and drives an LLM
    # round the live worker owns, so it refuses itself while a turn runs. A
    # main_loop double whose shown job is running stands for a live turn.
    it 'refuses add while a turn is live' do
      command, io, registry, _main = add_run
      live_job = registry.job(0)
      live_job.mark_running
      loop_double = Object.new
      loop_double.define_singleton_method(:shown_job) { live_job }
      command.instance_variable_set(:@main_loop, loop_double)

      command.handle('add')

      expect(registry.job(1)).to be_nil
      expect(io.string).to include('/jobs add is not available while a turn is running')
    end

  end

  # The short form of a switch (the owner's request): a bare id as the first word
  # is the job to make foreground, so switching takes /jobs 1 rather than
  # /jobs switch 1. The words still win, so a word is never read as an id.
  describe 'the bare-id short form' do
    it 'switches to an id given without the switch word' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)
      other = registry.add_job(kind: :sub_agent, requested_by: registry.job(0))

      out = run('1', registry)

      expect(registry.foreground).to eq(other.id)
      expect(out).to include('foreground job is now #1')
    end

    it 'accepts the id in the list form too (/jobs #1)' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)
      registry.add_job(kind: :sub_agent, requested_by: registry.job(0))

      run('#1', registry)

      expect(registry.foreground).to eq(1)
    end

    it 'names an id it does not retain instead of switching' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      out = run('99', registry)

      expect(registry.foreground).to eq(0)
      expect(out).to include('job #99 is not retained')
    end

    # A word is a word: /jobs bogus (and a bare /jobs) is still the list report,
    # not a switch to a job nothing names.
    it 'lists when the first word is not an id' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main)

      out = run('bogus', registry)

      expect(registry.foreground).to eq(0)
      expect(out).to include('Jobs - live (foreground marked *)')
    end
  end

  # /jobs delete <id> (#558): a real TurnEngineFactory + SystemSaver over a tmpdir,
  # so the disk half is exercised for real, not stubbed.
  describe '/jobs delete' do
    before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

    # A run with two saved jobs (main #0 foreground + sub_agent #1) written to a
    # tmpdir, plus the command wired with the real saver/factory/session id.
    def delete_run(saved:)
      workdir  = Dir.mktmpdir('jobs-delete-spec')
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      factory  = TurnEngineFactory.new(
        registry:,
        locator: SessionLocator.new(workdir, session_id: NAME_RUN_ID),
        settings: SystemSettings.from_options({}),
        file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
        system_saver: SystemSaver.new(SessionLocator.new(workdir, session_id: NAME_RUN_ID), registry, settings: SystemSettings.from_options({}), logger: Logger.new(File::NULL)),
        logger: Logger.new(File::NULL))
      main  = factory.add_turn_engine_job(kind: :main)
      child = factory.add_turn_engine_job(kind: :sub_agent, requested_by: main)
      saver = SystemSaver.new(SessionLocator.new(workdir, session_id: NAME_RUN_ID), registry, settings: SystemSettings.from_options({}), logger: Logger.new(File::NULL))
      registry.foreground = main.id
      saver.save_run if saved
      io = StringIO.new
      command = described_class.new(
        registry:, file_list: nil, ui: UI::Console.new(stdout: io),
        system_saver: saver, turn_engine_factory: factory,
        locator: SessionLocator.new(workdir, session_id: NAME_RUN_ID))
      [command, io, registry, child, workdir, saver]
    end

    it 'deletes a finished non-foreground job from disk and the registry' do
      command, io, registry, child, workdir = delete_run(saved: true)
      child.finish('done')
      dir = SessionLocator.new(workdir, session_id: NAME_RUN_ID).job_dir(child.id)
      expect(File.directory?(dir)).to be(true)

      command.handle("delete #{child.id}")

      expect(registry.job(child.id)).to be_nil
      expect(File.directory?(dir)).to be(false)
      system_data = JSON.parse(
        File.read(SessionLocator.new(workdir, session_id: NAME_RUN_ID).system_file_path), symbolize_names: true)
      expect(system_data[:jobs].map { |j| j[:id] }).to eq([0])
      expect(registry.foreground).to eq(0)
      expect(io.string).to include("job ##{child.id} (sub_agent) deleted from the run")
      FileUtils.remove_entry(workdir)
    end

    # Cleanup for one-off jobs: a factory-built job carries a real worker
    # thread, and deleting the job must end that thread too (Job#retire).
    it 'deleting a job ends its worker thread' do
      command, _io, _registry, child, workdir = delete_run(saved: false)
      child.finish('done')
      expect(child.worker&.alive?).to be true

      command.handle("delete #{child.id}")

      expect(child.worker).to be_nil
      FileUtils.remove_entry(workdir)
    end

    it 'refuses to delete the foreground job' do
      command, io, registry, _child = delete_run(saved: true)

      command.handle('delete 0')

      expect(registry.job(0)).not_to be_nil
      expect(registry.foreground).to eq(0)
      expect(io.string).to include('cannot delete the foreground job #0')
    end

    # The run's main job anchors the live roster: it cannot be deleted even when
    # the foreground has moved to a child, so /jobs never loses job #0 (no empty
    # live table). The foreground guard alone would not cover this once switched.
    it 'refuses to delete the main job even when it is not foreground' do
      command, io, registry, _child = delete_run(saved: false)
      registry.foreground = 1 # move the foreground off the main job

      command.handle('delete 0')

      expect(registry.job(0)).not_to be_nil
      expect(io.string).to include("job #0 is the run's main job; it cannot be deleted")
    end

    it 'refuses to delete a running non-foreground job' do
      command, io, registry, child = delete_run(saved: false)
      child.mark_running

      command.handle("delete #{child.id}")

      expect(registry.job(child.id)).not_to be_nil
      expect(io.string).to include('is running; it cannot be interrupted here')
    end

    it 'reports usage for a delete with no id' do
      command, io, _registry, _child = delete_run(saved: false)

      command.handle('delete')

      expect(io.string).to include('jobs delete <id>')
    end
  end
end
