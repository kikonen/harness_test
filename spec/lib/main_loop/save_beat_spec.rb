# frozen_string_literal: true

require 'spec_helper'
require 'logger'
require 'stringio'
require 'main_loop'
require 'job_registry'
require 'system_settings'

# The system-half writer stand-in (#725): counts the calls the beat makes.
class BeatSaver
  attr_reader :calls

  def initialize
    @calls = 0
  end

  def save_system_half
    @calls += 1
  end
end

# The run's save heartbeat, driven directly (#588): MainLoop::SaveBeat posts a
# :save ask onto every LIVE job's queue at a fixed cadence and refreshes the
# SYSTEM half that no job can persist for itself (#725). The main thread only
# POSTS; each job's worker performs the write (worker_spec covers the write).
RSpec.describe MainLoop::SaveBeat do
  let(:logger) { Logger.new(File::NULL) }
  let(:settings) do
    SystemSettings.from_options({ auto_save: true, output_palette: 'none' })
  end

  # An engine light enough for the save path: the beat only checks the job
  # has one (a chain of its own), and the manager answers the one call a real
  # SessionManager gets.
  def beat_turn_engine
    manager = Object.new
    manager.define_singleton_method(:owner_job=) { |_job| nil }
    manager.define_singleton_method(:save_job_session) { nil }
    Class.new do
      def initialize(manager)
        @manager = manager
      end

      def session_manager = @manager
    end.new(manager)
  end

  def build_beat(system_saver: BeatSaver.new, settings: self.settings)
    registry = JobRegistry.new(logger:)
    main = registry.add_job(kind: :main)
    main.attach_turn_engine(beat_turn_engine)
    background = registry.add_job(kind: :command, requested_by: main)
    background.attach_turn_engine(beat_turn_engine)
    beat = described_class.new(registry:, system_saver:, settings:, logger:)
    [beat, registry, main, background]
  end

  def stop_workers(registry)
    registry.jobs.each { |j| j.worker&.stop }
  end

  def posted_save?(job)
    job.event_queue.admit_arrived
    event = job.event_queue.peek_processable(accepted_kinds: [:save])
    !event.nil? && event.kind == :save
  end

  # A heartbeat ask is only useful to a job a live worker will READ, so the
  # specs start the job's own worker - worker_for starts it, as the loop does.
  it 'posts one :save on every job queue once the interval has passed' do
    beat, registry, main, background = build_beat
    main.worker       = registry.worker_for(main)
    background.worker = registry.worker_for(background)
    beat.instance_variable_set(:@next_save_beat, 0)

    beat.beat

    expect(posted_save?(main)).to be true
    expect(posted_save?(background)).to be true
    beat.beat
    expect(main.event_queue.staged_size +
           (main.event_queue.inbox_empty? ? 0 : 1)).to eq(1)
  ensure
    stop_workers(registry)
  end

  it 'takes no action before the interval has passed' do
    beat, registry, main, = build_beat

    beat.beat

    expect(posted_save?(main)).to be false
  ensure
    stop_workers(registry)
  end

  # A restored or stopped job has NO worker to read its queue. Asking it
  # posted events nothing ever consumed - they piled up every interval.
  it 'asks no job that has no live worker to take the ask' do
    beat, registry, main, background = build_beat
    main.worker = registry.worker_for(main)
    beat.instance_variable_set(:@next_save_beat, 0)

    beat.beat

    expect(posted_save?(main)).to be true
    expect(background.event_queue.inbox_empty?).to be(true)
  ensure
    stop_workers(registry)
  end

  # A finished one-off keeps a PARKED-BUT-ALIVE worker until the retention
  # trim retires it, so the liveness guard alone never excludes it and the
  # heartbeat re-saved its now-static chain every beat forever (#665). The
  # exit save writes a finished job regardless, so the beat must skip it while
  # a live job on the same roster is still asked.
  it 'asks no finished job whose parked worker is still alive (#665)' do
    beat, registry, main, background = build_beat
    main.worker       = registry.worker_for(main)
    background.worker = registry.worker_for(background)
    background.finish # finished, but its worker thread stays alive until trim
    expect(background.finished?).to be true
    expect(background.worker.alive?).to be true
    beat.instance_variable_set(:@next_save_beat, 0)

    beat.beat

    expect(posted_save?(main)).to be true
    expect(posted_save?(background)).to be false
  ensure
    stop_workers(registry)
  end

  # issue #766: the beat is periodic, so its per-job ask is a DEBUG line -
  # an info line per job per interval is the noise the issue names. (The
  # system half keeps its info line, but only when it actually wrote, #725.)
  context 'with a capturing logger' do
    let(:log_io) { StringIO.new }
    let(:logger) { Logger.new(log_io) }

    it 'logs the per-job ask at debug, never at info' do
      beat, registry, main, = build_beat
      main.worker = registry.worker_for(main)
      beat.instance_variable_set(:@next_save_beat, 0)

      beat.beat

      expect(log_io.string).to match(/DEBUG.*save requested \(heartbeat\)/)
      expect(log_io.string).not_to match(/INFO.*save requested/)
    ensure
      stop_workers(registry)
    end
  end

  # The beat's OTHER half (#725): the system record (system.json, each
  # job.json, each replay.json) is main's alone to write - no job can persist
  # it for itself - and until now only the exit save or an explicit /save
  # wrote it. A fatal crash therefore lost every job started since the last
  # of those.
  it 'writes the system half on the beat that asks the jobs' do
    saver = BeatSaver.new
    beat, registry, main, = build_beat(system_saver: saver)
    main.worker = registry.worker_for(main)
    beat.instance_variable_set(:@next_save_beat, 0)

    beat.beat

    expect(posted_save?(main)).to be true
    expect(saver.calls).to eq(1)
  ensure
    stop_workers(registry)
  end

  # --no-auto-save (or 'auto_save: false') stops the periodic writing, this
  # write included; the asks stay, since the worker-side gates own those.
  it 'writes no system half when auto-save is off, and still asks the jobs' do
    saver = BeatSaver.new
    beat, registry, main, = build_beat(
      system_saver: saver,
      settings: SystemSettings.from_options({ auto_save: false })
    )
    main.worker = registry.worker_for(main)
    beat.instance_variable_set(:@next_save_beat, 0)

    beat.beat

    expect(posted_save?(main)).to be true
    expect(saver.calls).to eq(0)
  ensure
    stop_workers(registry)
  end

  # A beat that fails must not end the run: the chains went out on their own
  # asks and the next beat retries.
  it 'a failing system write is logged, not raised into the tick' do
    beat, registry, = build_beat(system_saver: Object.new)
    beat.instance_variable_set(:@next_save_beat, 0)

    expect { beat.beat }.not_to raise_error
  ensure
    stop_workers(registry)
  end
end
