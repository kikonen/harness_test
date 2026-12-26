# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'chain'
require 'output_budget'
require 'result_spill'
require 'session_locator'
require 'spill_reclaimer'

# issue #869: the POLICY half of the reclaim. An entry is evictable when its
# content names a spill file that STILL EXISTS (a removed spill leaves the
# preview as the only copy) and it is old enough to be stale. The rewrite and
# the measurement invalidation are Session's; the firing point is
# SessionManager's.
RSpec.describe SpillReclaimer do
  # A fixture session id (the run's SessionLocator names the session dir).
  let(:session_id) { 'aaaaaaaa-0000-0000-0000-000000000000' }

  around do |example|
    Dir.mktmpdir('reclaim-spec') do |dir|
      @dir   = dir
      @spill = ResultSpill.new(SessionLocator.new(dir, session_id: session_id))
      example.run
    end
  end

  let(:reclaimer) { described_class.new(result_spill: @spill) }

  def spill_path(seq)
    @spill.write('file.read', seq, "full output #{seq}")
  end

  # A chain entry exactly as ToolCallRunner#budget_result leaves a capped
  # result: the preview plus the notice naming the spill file.
  def result_naming(id, path, preview = 'preview')
    body = "#{preview}\n#{OutputBudget.notice(50_000, spill: path)}"
    Chain::ToolResult.new(tool_call_id: id, content: body)
  end

  def spilled_chain(count)
    paths = Array.new(count) { |i| spill_path(i + 1) }
    [Chain::User.new(content: 'go')] +
      paths.each_with_index.map { |p, i| result_naming("t#{i}", p) }
  end

  it 'evicts the stale spilled results, the note naming the spill path' do
    slots = reclaimer.slots(spilled_chain(7))

    # 7 spilled, keep the newest 5 -> the 2 oldest (indices 1 and 2) go.
    expect(slots.keys).to eq([1, 2])
    expect(slots[1]).to include('file.read-1.txt')
    expect(slots[1]).to include('context reclaimed')
    # The newest spills (indices 3..7) are kept verbatim - not in the slots.
    expect(slots.keys).not_to include(3, 4, 5, 6, 7)
  end

  it 'keeps everything while the count is inside the window' do
    expect(reclaimer.slots(spilled_chain(3))).to be_empty
  end

  it 'takes the keep window from the constructor' do
    reclaimer = described_class.new(result_spill: @spill, keep: 1)

    expect(reclaimer.slots(spilled_chain(3)).keys).to eq([1, 2])
  end

  it 'does not evict a result whose spill file is gone' do
    path = spill_path(1)
    FileUtils.rm_f(File.join(@dir, path))
    messages = [Chain::User.new(content: 'go'), result_naming('t0', path)]

    # The preview is the only copy left, so it stays.
    expect(reclaimer.slots(messages)).to be_empty
  end

  it 'does not evict a result naming a path outside this job spill dir' do
    messages = [Chain::User.new(content: 'go'),
                result_naming('t0', 'tmp/elsewhere.txt')]

    expect(reclaimer.slots(messages)).to be_empty
  end

  it 'ignores entries that are not tool results and results without a notice' do
    messages = [
      Chain::User.new(content: 'read the full text saved to x.txt)'),
      Chain::ToolResult.new(tool_call_id: 't0', content: 'just a result')
    ]

    expect(reclaimer.slots(messages)).to be_empty
  end

  it 'returns an empty hash when nothing is evictable' do
    expect(described_class.new(result_spill: @spill).slots([])).to eq({})
  end
end
