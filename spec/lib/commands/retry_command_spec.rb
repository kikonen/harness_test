# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'job_registry'
require 'commands/retry_command'

# issue #235: /retry must re-send the session chain on a worker thread (the
# single-thread I/O rule, issue #40). The bug: it ran synchronously on the
# main thread, so the LLM round had no spinner and any dialog blocked the
# console - the log moved but the console looked totally stuck. The command
# reaches the TurnEngine through the foreground job (#286), so the
# engine double rides on a real registry's main job.
#
# issue #742: a connection failure hits every live job, so /retry heals EVERY
# job whose chain ends unanswered - the foreground through the run loop, every
# other through its own worker's queue.
RSpec.describe Commands::RetryCommand do
  let(:session_manager) { double('session_manager', retry: nil) }
  # The command reads session.pending? itself: nothing to replay is its own
  # report line, not a round that raises.
  let(:session) { double('session', pending?: true) }
  let(:turn_engine) do
    double('turn engine', session_manager: session_manager,
                     session: session, aborted_turn_stats_line: nil)
  end
  let(:io) { StringIO.new }
  let(:ui) { UI::Console.new(stdout: io) }

  # A second job (#742): a sub-agent whose chain also ends unanswered.
  let(:bg_session) { double('bg_session', pending?: true) }
  let(:bg_session_manager) { double('bg_session_manager', retry: nil) }
  let(:bg_turn_engine) do
    double('bg_turn_engine', session_manager: bg_session_manager,
                        session: bg_session, aborted_turn_stats_line: nil)
  end

  # Stub the run loop's drain state: begin_turn takes the QueuedEvent and runs
  # its block synchronously. The spec does not need a real task thread - only
  # the protocol contract: the block must perform the re-send.
  def loop_double
    double('main_loop').tap do |d|
      allow(d).to receive(:begin_turn) do |event|
        # The real loop runs the block on the worker, where the mini-turn
        # absorbs a raise - the double absorbs it too.
        event.block.call
      rescue StandardError
        # absorbed, as the mini-turn does
      end
      allow(d).to receive(:shown_job) { nil }
    end
  end

  def loop_double_with_capture(capture)
    double('main_loop').tap do |d|
      allow(d).to receive(:begin_turn) do |event|
        capture.call(event.block)
        event.block.call
      rescue StandardError
        # absorbed, as the mini-turn does
      end
      allow(d).to receive(:shown_job) { nil }
    end
  end

  def command(main_loop = loop_double)
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, turn_engine:)
    described_class.new(registry:, file_list: nil, ui:, main_loop:)
  end

  def run_with_captured_block
    block = nil
    cmd = command(loop_double_with_capture(block = ->(blk) { block = blk }))
    cmd.handle('')
    block
  end

  # The multi-job shape (#742): the main job plus one sub-agent job, both with
  # a pending chain. The sub-agent's worker is stubbed, so no thread spawns -
  # its posted event waits on the real queue for the spec to admit.
  def two_job_command
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, turn_engine:)
    bg = registry.add_job(kind: :sub_agent, turn_engine: bg_turn_engine)
    allow(bg).to receive(:worker).and_return(double('worker'))
    main_loop = loop_double
    cmd = described_class.new(registry:, file_list: nil, ui:, main_loop:)
    [cmd, bg, main_loop]
  end

  it 'runs the re-send inside a worker (I/O routed through the drain loop)' do
    block = run_with_captured_block

    expect(block).to be_a(Proc)
    expect(session_manager).to have_received(:retry)
  end

  # Nothing to replay is the ANSWER to the request, so the command says it on
  # the spot: no round, no spinner, no [task error].
  it 'reports a session with nothing to replay instead of starting a round' do
    allow(session).to receive(:pending?) { false }
    main_loop = loop_double
    cmd = command(main_loop)

    cmd.handle('')

    expect(io.string).to include(
      'nothing to retry - no job\'s chain ends on an unanswered request'
    )
    expect(main_loop).not_to have_received(:begin_turn)
    expect(session_manager).not_to have_received(:retry)
  end

  # The [task error] line is the LOOP's report (its drain state hands the error
  # to CommandHandler#report_turn_error, pinned in main_loop_spec); this spec
  # only pins that a raising round reaches the loop as an error: the real loop
  # runs the block in a mini-turn that absorbs it, so the double must too.
  it 'hands a raising round to the loop as the turn error' do
    allow(session_manager).to receive(:retry).and_raise('boom')

    expect { command.handle('') }.not_to raise_error
  end

  # issue #742: the foreground's retry rides begin_turn as before; the
  # background job's retry rides its OWN worker's queue, which admits it as a
  # round (or as a mini-turn while one of its own is live).
  it 'retries a background job on its own worker queue' do
    cmd, bg, main_loop = two_job_command

    cmd.handle('')

    expect(main_loop).to have_received(:begin_turn).once
    expect(session_manager).to have_received(:retry)

    event = bg.event_queue.admit_next(timeout: 0.1)
    expect(event).not_to be_nil
    expect(event.kind).to eq(:retry)
    expect(event.job_id).to eq(bg.id)
    event.block.call
    expect(bg_session_manager).to have_received(:retry)
  end

  # The note names the jobs once the shape is not the foreground alone: a
  # background round has no console until its job is shown.
  it 'names the retried jobs when a background job joins' do
    cmd, = two_job_command

    cmd.handle('')

    expect(io.string).to include('retrying job #0 (foreground), job #1')
  end

  # A finished job already answered its requester; a mid-round job has an
  # in-flight request that commits or fails its chain - retrying either would
  # post a redundant round. Only the foreground is retried.
  it 'skips finished and mid-round jobs' do
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, turn_engine:)
    done = registry.add_job(kind: :sub_agent, turn_engine: bg_turn_engine)
    done.restore_status(:finished)
    live = registry.add_job(kind: :sub_agent, turn_engine: bg_turn_engine)
    live.mark_running
    allow(done).to receive(:worker).and_return(double('worker'))
    allow(live).to receive(:worker).and_return(double('worker'))
    main_loop = loop_double
    cmd = described_class.new(registry:, file_list: nil, ui:, main_loop:)

    cmd.handle('')

    expect(main_loop).to have_received(:begin_turn).once
    expect(done.event_queue.admit_next(timeout: 0.05)).to be_nil
    expect(live.event_queue.admit_next(timeout: 0.05)).to be_nil
  end
end