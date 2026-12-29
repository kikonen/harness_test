# frozen_string_literal: true

require 'badges'
require 'job_registry'
require 'logger'

# The badge vocabulary the status line and the replay headers share: pure
# string builders. The loop's own frames (spinner, modeline) stay pinned in
# main_loop_spec; this file pins the builders themselves.
RSpec.describe Badges do
  let(:logger) { Logger.new(File::NULL) }

  # The consent/stream labels live under engine#settings; the plan label is
  # harness-owned. A stand-in settings answers the posture labels.
  def posture_turn_engine(consent, stream, plan = nil)
    settings = Object.new
    settings.define_singleton_method(:command_mode_label) { consent }
    settings.define_singleton_method(:stream_mode_label) { stream }
    h = Object.new
    h.define_singleton_method(:settings) { settings }
    h.define_singleton_method(:plan_mode_label) { plan }
    h
  end

  def main_job
    JobRegistry.new(logger:).add_job(kind: :main)
  end

  describe '#job_tag' do
    it 'names every job the same way, main included' do
      expect(described_class.job_tag(main_job)).to eq('[job 0 main]')
    end

    it 'carries +N inside the brackets and nothing at zero' do
      expect(described_class.job_tag(main_job, peers: 2)).to eq('[job 0 main +2]')
      expect(described_class.job_tag(main_job)).to eq('[job 0 main]')
    end

    it 'is nil with no job at all' do
      expect(described_class.job_tag(nil)).to be_nil
    end
  end

  describe '#mode_badge' do
    it 'is nil when every label is nil (safety check off, no posture)' do
      expect(described_class.mode_badge(posture_turn_engine(nil, nil))).to be_nil
    end

    it 'brackets the bare label for display' do
      expect(described_class.mode_badge(posture_turn_engine('MANUAL', nil)))
        .to eq('[MANUAL]')
      expect(described_class.mode_badge(posture_turn_engine('AUTO-APPROVE', nil)))
        .to eq('[AUTO-APPROVE]')
      expect(described_class.mode_badge(posture_turn_engine('YOLO', nil))).to eq('[YOLO]')
    end

    it 'adds the stream tag alongside the consent tag' do
      expect(described_class.mode_badge(posture_turn_engine('MANUAL', 'STREAM')))
        .to eq('[MANUAL] [STREAM]')
    end

    it 'shows only the stream tag when the consent label is nil' do
      expect(described_class.mode_badge(posture_turn_engine(nil, 'STREAM'))).to eq('[STREAM]')
    end

    it 'shows no stream tag when streaming is off' do
      expect(described_class.mode_badge(posture_turn_engine('MANUAL', nil))).to eq('[MANUAL]')
    end

    it 'adds the plan tag alongside the consent and stream tags' do
      expect(described_class.mode_badge(posture_turn_engine('MANUAL', 'STREAM', 'PLAN')))
        .to eq('[MANUAL] [STREAM] [PLAN]')
    end

    it 'shows no plan tag when planning is off' do
      expect(described_class.mode_badge(posture_turn_engine('MANUAL', 'STREAM', nil)))
        .to eq('[MANUAL] [STREAM]')
    end

    it 'is nil for a turn_engine that has no posture at all' do
      expect(described_class.mode_badge(nil)).to be_nil
    end
  end

  describe '#retry_badge' do
    # The builder asks the JOB's own retryable? - the one predicate /retry
    # gates on. What makes a job retryable is Job's contract, pinned
    # end-to-end by the modeline examples in main_loop_spec.
    it 'flags a job left mid-turn' do
      expect(described_class.retry_badge(double('job', retryable?: true))).to eq('[retry?]')
    end

    it 'is nil when the job is not retryable' do
      expect(described_class.retry_badge(double('job', retryable?: false))).to be_nil
    end

    it 'is nil with no job at all' do
      expect(described_class.retry_badge(nil)).to be_nil
    end
  end

  describe '#turn_badge' do
    it 'names the job and the posture on the same badge' do
      job = JobRegistry.new(logger:).add_job(kind: :command)
      expect(described_class.turn_badge(job:, turn_engine: posture_turn_engine('YOLO', nil)))
        .to eq('[job 0 command] [YOLO]')
    end

    it 'carries the +N marker through' do
      expect(described_class.turn_badge(job: main_job, peers: 1)).to eq('[job 0 main +1]')
    end

    it 'is nil with neither a job nor a turn_engine' do
      expect(described_class.turn_badge(job: nil, turn_engine: nil)).to be_nil
    end
  end
end
