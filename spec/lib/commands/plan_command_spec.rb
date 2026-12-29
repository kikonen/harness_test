# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'job_registry'
require 'commands/plan_command'

# issue #359: /plan flips the planning posture. It is per-conversation TurnEngine
# state (#286: a #286 sub-agent must not be forced into planning mode by a
# toggle on the foreground), so the command talks to the TurnEngine - a thin
# engine double exposing the posture is enough. Advisory by the owner's
# decision: the command gates nothing.
RSpec.describe Commands::PlanCommand do
  # A TurnEngine stand-in owning the planning posture exactly as TurnEngine does.
  def build_turn_engine(plan: false)
    h = Object.new
    h.instance_variable_set(:@plan, plan)
    h.define_singleton_method(:plan?) { @plan }
    h.define_singleton_method(:plan=) { |val| @plan = (val == true) }
    h.define_singleton_method(:toggle_plan) do
      self.plan = !plan?
      plan? ? "PLAN" : nil
    end
    h.define_singleton_method(:plan_mode_label) { plan? ? "PLAN" : nil }
    h
  end

  let(:io) { StringIO.new }
  let(:ui) { UI::Console.new(stdout: io) }

  def command(turn_engine = build_turn_engine)
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    registry.add_job(kind: :main, turn_engine:)
    described_class.new(registry:, file_list: nil, ui: ui)
  end

  describe 'the help entry (issue #323 contract)' do
    it 'declares a HELP entry whose usage starts with its registered name' do
      help = described_class.help

      expect(help.usage).to start_with('plan')
      expect(help.summary).not_to be_empty
      expect(CommandHelp::GROUPS).to have_key(help.group)
    end
  end

  it 'toggles the posture on a bare /plan and acks the new label' do
    turn_engine = build_turn_engine
    command(turn_engine).handle('')

    expect(turn_engine.plan?).to be(true)
    expect(io.string).to include('[PLAN]')
    expect(io.string).to include('Advisory mode: no tool is refused')
  end

  it 'toggles back off with a second /plan' do
    turn_engine = build_turn_engine(plan: true)
    command(turn_engine).handle('')

    expect(turn_engine.plan?).to be(false)
    # Off is the default, so the ack names the off state, not a badge.
    expect(io.string).to include('[PLANNING OFF]')
  end

  it 'sets the posture explicitly with on and off' do
    turn_engine = build_turn_engine
    command(turn_engine).handle('on')
    expect(turn_engine.plan?).to be(true)

    command(turn_engine).handle('off')
    expect(turn_engine.plan?).to be(false)
  end

  it 'reports the current posture with status without changing it' do
    turn_engine = build_turn_engine(plan: true)
    command(turn_engine).handle('status')

    expect(turn_engine.plan?).to be(true)
    expect(io.string).to include('[PLAN]')
  end

  it 'states the advisory expectation when the mode is on' do
    command(build_turn_engine(plan: true)).handle('status')

    expect(io.string).to include('draft and iterate a plan with plan.add')
    expect(io.string).to include('no tool is refused')
  end

  it 'shows usage for an argument that is not a posture keyword' do
    command(build_turn_engine).handle('quiet-harbor')

    expect(io.string).to include('usage: /plan')
  end
end
