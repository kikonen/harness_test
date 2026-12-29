# frozen_string_literal: true

# Issue #792 repro: a worker blocked in Worker#request (a ui.dialog waiting on a
# human) reaches no safe point, so a :save ask posted meanwhile never gets served
# and the chain never reaches disk. The fix writes the job's own session BEFORE
# the block. This proves it end to end against a REAL TurnEngine/SessionManager and
# reads the job's messages.json back off disk - no doubles.
#
# Run from a fresh clone (rspec, not the suite - bin/rspec runs spec/ only):
#   bundle exec rspec analysis/792/repro_spec.rb
#
# Reverting just the `perform_save(tag: "before blocking")` line in
# lib/worker.rb makes this fail: no messages.json exists at all.

require 'spec_helper'
require 'json'
require_relative '../../spec/lib/turn_engine/turn_engine_spec_support'

RSpec.describe 'a blocked request writes the chain (#792)' do
  include TurnEngineSpecSupport

  it 'the job messages.json on disk carries the question while the worker waits' do
    engine = build_turn_engine_with_responses([{ content: 'done' }])
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    job = registry.add_job(kind: :main)
    job.attach_turn_engine(engine)
    engine.session_manager.job_id = job.id

    session = engine.session
    session.add_user('which branch?')
    session.add_assistant_message(
      { role: 'assistant', content: nil,
        tool_calls: [{ id: 'call_dlg', function: { name: 'ui.dialog', arguments: '{}' } }] }
    )

    worker = Worker.new(registry:, job:, logger: Logger.new(File::NULL))
    worker.prepare(turn_engine: engine)
    worker.start
    worker.submit_block(kind: :compact,
                        block: -> { Worker.current.request(:dialog) })

    msg = nil
    30.times do
      msg = worker.poll(0.5)
      break if msg && msg[:type] == :__request__
    end
    expect(msg[:type]).to eq(:__request__)

    # The save lands under the dot-prefixed .harness tree, so the glob has to
    # descend into it.
    path = Dir.glob(File.join(workdir, '**', SessionLocator::MESSAGES_FILE),
                    File::FNM_DOTMATCH).first
    expect(path).not_to be_nil, 'no messages.json on disk while the worker blocks'

    chain = JSON.parse(File.read(path))
    expect(chain.flatten.to_s).to include('call_dlg')

    worker.respond('ok')
    worker.stop(1)
  end
end