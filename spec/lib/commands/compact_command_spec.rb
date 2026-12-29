# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'logger'
require 'job_registry'
require 'commands/compact_command'

# issue #70: /compact must report the resulting context size so the user can
# verify that compaction freed space without burning tokens on a follow-up.
#
# issue #253: the summary is an LLM round, so it must run on a worker thread
# (the single-thread I/O rule, issue #40). Output lines are emitted through
# the job's event queue (Reporting#emit_line), not written to a stream from
# the worker thread. The command reaches the TurnEngine through the foreground
# job (#286), so the spec carries the engine on a real registry's
# main job. Increment 4c runs the round for real: a worker on the registry and
# a MainLoop double whose begin_turn only POSTS the QueuedEvent, exactly like
# the loop's drain state - the drain itself is the loop's ticks, which this
# spec drives with #drain_to (the same shape main_loop_spec uses).
RSpec.describe Commands::CompactCommand do
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:result) do
    {
      summary: 'summary text',
      before: 10,
      after: 4,
      retained: 2,
      context_before: '🧠 ctx ~62100/65536 (95%)',
      context_line: '🧠 ctx ~523/65536 (1%)'
    }
  end
  let(:manager) { double('session_manager', compact_session: result) }

  # A minimal stand-in for TurnEngine providing only what the command uses.
  def build_turn_engine
    Class.new do
      attr_accessor :session, :session_manager

      # Worker#record_worker_error logs a raising round through the harness logger.
      def logger = @logger ||= Logger.new(File::NULL)

      def initialize(session, manager)
        @session         = session
        @session_manager = manager
      end
    end.new(session, manager)
  end

  let(:turn_engine) { build_turn_engine }
  let(:io) { StringIO.new }
  let(:ui) { UI::Console.new(stdout: io) }

  # A real registry whose main job carries the engine (#286): the command reads
  # the engine through registry.foreground_job.turn_engine.
  def registry_with_turn_engine
    JobRegistry.new(logger: Logger.new(File::NULL)).tap { |r| r.add_job(kind: :main, turn_engine:) }
  end

  # A MainLoop stand-in for the drain STATE (#286 step 3): begin_turn only POSTS
  # the QueuedEvent on the shown job's worker and returns the job - it never
  # waits, and it renders nothing (so anything on the console came from the
  # main thread or the drain, never from the worker).
  def loop_double(registry)
    loop_ = Object.new
    loop_.define_singleton_method(:begin_turn) do |event|
      job = registry.foreground_job
      (job.worker || registry.worker_for(job)).event_queue.post(event)
      job
    end
    # Command#turn_live? reads live-ness off the loop's shown job.
    loop_.define_singleton_method(:shown_job) { registry.foreground_job }
    loop_
  end

  # One run of MainLoop#run's drain state: read the registry until the job's
  # :done finishes it, rendering each event like the loop's tick does.
  let(:renderer) { UI::Renderer.new(ui: ui) }

  def drain_to(registry)
    job = registry.foreground_job
    deadline = Time.now + 5
    until Time.now >= deadline
      event = registry.tick(0.1)
      next if event.nil?
      # The round's :done ends its TURN, not the job (main_loop_spec pins that),
      # so waiting for job.finished? here ran every example to the deadline.
      break if event[:type] == :done

      ui.puts(renderer.line(type: event[:type], content: event[:content],
                            origin: event[:origin]))
    end
    job
  end

  def command(registry)
    described_class.new(file_list: nil, registry:, ui:,
                        main_loop: loop_double(registry))
  end

  it 'runs the compaction inside a worker (I/O routed through the drain loop)' do
    registry = registry_with_turn_engine
    command(registry).handle('')
    drain_to(registry)

    expect(manager).to have_received(:compact_session)
  end

  it 'prints the resulting context size after compaction' do
    registry = registry_with_turn_engine
    command(registry).handle('')
    drain_to(registry)

    expect(io.string).to include(
      "Session compacted: 10 messages -> 4 messages (2 recent retained)."
    )
    expect(io.string).to include(
      "🧠 ctx ~62100/65536 (95%) -> 🧠 ctx ~523/65536 (1%)"
    )
    expect(io.string).to include("Summary:\nsummary text")
  end

  it 'omits the context line when before or after is missing' do
    result[:context_before] = nil

    registry = registry_with_turn_engine
    command(registry).handle('')
    drain_to(registry)
    expect(io.string).not_to match(/🧠 ctx/)

    result[:context_before] = '🧠 ctx ~62100/65536 (95%)'
    result[:context_line]   = nil

    registry = registry_with_turn_engine
    command(registry).handle('')
    drain_to(registry)
    expect(io.string).not_to match(/🧠 ctx/)

    result[:context_before] = '🧠 ctx ~62100/65536 (95%)'
    result[:context_line]   = '🧠 ctx ~523/65536 (1%)'
  end

  # The round announces its own wait before its block runs, so a /compact always
  # has a spinner message of its own instead of the loop's bare default. The
  # loop renders it; this spec pins that the round carries it.
  it 'the round states its own wait so the spinner has a message' do
    registry = registry_with_turn_engine
    command(registry).handle('')
    drain_to(registry)

    detail = registry.foreground_job.buffer.latest_head(:spinner_detail)
    expect(detail.content).to eq(message: 'Compacting session')
  end

  # The [task error] line is the LOOP's report (its drain state hands the error
  # to CommandHandler#report_turn_error), so a command spec no longer asserts
  # it - it asserts the worker SURVIVES a raising round.
  it 'keeps the worker parked after a raising round' do
    registry = registry_with_turn_engine
    allow(manager).to receive(:compact_session).and_raise(RuntimeError, 'boom')
    worker = registry.worker_for(registry.foreground_job)

    command(registry).handle('')
    drain_to(registry)

    expect(worker.alive?).to be true
  end

  it 'emits lines as job events instead of writing to the stream' do
    registry = registry_with_turn_engine
    command(registry).handle('')
    drain_to(registry)

    # The worker wrote nothing to the stream: the console holds only what the
    # command's main-thread report rendered, and the durable record carries the
    # lines themselves.
    expect(registry.foreground_job.buffer.tail.map(&:content)).to include(
      'Session compacted: 10 messages -> 4 messages (2 recent retained).'
    )
    expect(registry.foreground_job.buffer.tail.map(&:origin).uniq).to eq([:command])
  end
end
