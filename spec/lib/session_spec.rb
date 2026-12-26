# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'tmpdir'

RSpec.describe Session do
  let(:session) { described_class.new('system prompt', file_cache: SessionFileCache.new) }

  describe '#context_used' do
    it 'returns nil when there is no conversation yet' do
      expect(session.context_used).to be_nil
    end

    it 'reports the last response usage when available' do
      session.add_user('hello')
      session.add_assistant('hi')
      session.record_stats(usage: { prompt_tokens: 1234, total_tokens: 1500 })

      expect(session.context_used).to eq(tokens: 1234, estimated: false)
    end

    it 'prefers the last-call prompt_tokens over the accumulated usage' do
      # Multi-iteration turn: usage.prompt_tokens is the sum across calls
      # (overcounts), stats[:prompt_tokens] is the last call only (issue #81).
      session.add_user('hello')
      session.add_assistant('hi')
      session.record_stats(
        prompt_tokens: 35_000,
        usage: { prompt_tokens: 65_000, total_tokens: 70_000 }
      )

      expect(session.context_used).to eq(tokens: 35_000, estimated: false)
    end

    it 'falls back to a rough estimate when usage is missing' do
      session.add_user('a' * 160) # 160 chars -> ~40 tokens at 4 chars/token
      result = session.context_used

      expect(result[:estimated]).to be(true)
      expect(result[:tokens]).to be > 0
    end
  end

  describe '#context_estimate (issue #126)' do
    it 'returns nil when there is no conversation yet' do
      expect(session.context_estimate).to be_nil
    end

    it 'estimates the CURRENT chain even when last_stats reports a smaller number' do
      session.add_user('a' * 160)
      session.add_assistant('b' * 160)
      # A stale, small reported usage must NOT mask the larger live chain.
      session.record_stats(usage: { prompt_tokens: 5, total_tokens: 9 })

      expect(session.context_estimate[:tokens]).to be > 5
    end

    it 'grows as the chain grows (live, not a frozen snapshot)' do
      session.add_user('a' * 40)
      small = session.context_estimate[:tokens]
      session.add_assistant('b' * 400)
      expect(session.context_estimate[:tokens]).to be > small
    end
  end

  # issue #449: an inlined image is the one thing most likely to overflow the
  # window, so its base64 length must be COUNTED by the estimate - otherwise
  # the compact trigger never fires for a megabyte data URI.
  describe '#estimate_tokens counts inlined images (issue #449)' do
    it 'counts image base64 beside the text content' do
      text_only  = [Chain::ToolResult.new(tool_call_id: 'c1', content: 'shot')]
      with_image = [Chain::ToolResult.new(
        tool_call_id: 'c1', content: 'shot',
        images: [{ mime_type: 'image/png', base64: 'x' * 400 }]
      )]

      expect(session.estimate_tokens(with_image))
        .to eq(session.estimate_tokens(text_only) + 100)
    end

    it 'counts every image of a message' do
      one = [Chain::ToolResult.new(tool_call_id: 'c1', content: 's',
                                            images: [{ base64: 'x' * 400 }])]
      two = [Chain::ToolResult.new(tool_call_id: 'c1', content: 's',
                                            images: [{ base64: 'x' * 400 },
                                                     { base64: 'x' * 400 }])]

      expect(session.estimate_tokens(two)).to eq(session.estimate_tokens(one) + 100)
    end
  end

  # issue #216: the live estimate is ANCHORED to the last server-reported
  # prompt-token count so the spinner shows numbers in the same ballpark as
  # the compact trigger (which uses prompt_tokens), not a wildly different
  # from-scratch chars/4 estimate of the same chain.
  describe '#anchored_estimate (issue #216)' do
    it 'falls back to the raw estimate when no anchor is recorded' do
      session.add_user('a' * 160)
      expect(session.anchored_estimate(session.chain.to_a))
        .to eq(session.estimate_tokens(session.chain.to_a))
    end

    it 'grows live from the server-reported count (anchor + new messages)' do
      session.add_user('hello')
      session.add_assistant('hi')
      # Server saw these 3 messages (system + user + assistant) and reported
      # 127446 tokens for them (the issue's scenario).
      session.record_prompt_tokens(127_446, session.chain.size)

      before = session.anchored_estimate(session.chain.to_a)
      expect(before).to eq(127_446)

      # A mid-turn tool result (800 chars -> 200 tokens at 4 chars/token) is
      # appended: the estimate grows from the TRUE 127446, not a from-scratch
      # re-estimate (~33000) of the whole chain.
      session.chain.tool_result({ role: 'tool', tool_call_id: 't1', content: 'x' * 800 })
      expect(session.anchored_estimate(session.chain.to_a)).to eq(127_446 + 200)
    end

    it 'ignores a non-positive count (no anchor set)' do
      session.add_user('hello')
      session.record_prompt_tokens(0, session.chain.size)

      expect(session.instance_variable_get(:@token_anchor)).to be_nil
    end

    it 'degrades to the raw estimate when the chain no longer starts with the anchored prefix' do
      session.add_user('original')
      session.record_prompt_tokens(50_000, session.chain.size)

      # Simulate in-loop compaction: the chain is replaced with a shorter,
      # different chain. The anchor prefix no longer matches, so the raw
      # estimate applies (anchoring to 50000 would be absurdly wrong).
      session.chain.replace_with([{ role: 'system', content: 'system prompt' },
                                { role: 'user', content: 'short' }])

      expect(session.anchored_estimate(session.chain.to_a))
        .to eq(session.estimate_tokens(session.chain.to_a))
    end
  end

  # issue #624: the DISPLAYED context must track the CURRENT chain in a long
  # tool loop - context_used reports the last MEASURED request and lags the
  # tool results appended after it, which is what in-loop compaction reports
  # when it fires.
  describe '#context_current (issue #624)' do
    it 'is the measured size while nothing has been appended since the call' do
      session.add_user('hello')
      session.add_assistant('hi')
      session.record_stats(prompt_tokens: 12_000)
      session.record_prompt_tokens(12_000, session.chain.size)

      expect(session.context_current).to eq(tokens: 12_000, estimated: false)
    end

    it 'grows past the last measured request when tool output was appended' do
      session.add_user('hello')
      session.add_assistant('hi')
      session.record_stats(prompt_tokens: 12_000)
      session.record_prompt_tokens(12_000, session.chain.size)
      session.chain.tool_result({ role: 'tool', tool_call_id: 't1', content: 'x' * 800 })

      current = session.context_current
      expect(current[:tokens]).to eq(12_200)
      expect(current[:estimated]).to be(true)
    end

    it 'falls back to context_used when no anchor was recorded' do
      session.add_user('hello')
      session.add_assistant('hi')
      session.record_stats(prompt_tokens: 12_000)

      expect(session.context_current).to eq(tokens: 12_000, estimated: false)
    end

    it 'is nil with no conversation' do
      expect(session.context_current).to be_nil
    end
  end

  # issue #869: the soft tier's mechanism half. Evicting a stale spilled body
  # is a REPLACE (entries are frozen), and the rewrite and the measurement
  # invalidation are ONE operation: the last server measurement and the frozen
  # anchor both describe the PRE-prune chain, and leaving either would make
  # context_current report the size the reclaim was supposed to drop.
  describe '#prune_spilled_results (issue #869)' do
    def tool_round(id, content)
      session.add_assistant_message(
        { role: 'assistant', content: nil,
          tool_calls: [{ id:, function: { name: 'file.read', arguments: '{}' } }] }
      )
      session.chain.tool_result({ role: 'tool', tool_call_id: id, content: })
    end

    it 'replaces the named bodies and keeps every call answered' do
      session.add_user('go')
      tool_round('t1', 'huge preview')

      count = session.prune_spilled_results(3 => 'pointer note')

      expect(count).to eq(1)
      expect(session.chain[3].tool_call_id).to eq('t1')
      expect(session.chain[3].content).to eq('pointer note')
      expect(session.unanswered_tool_calls).to be_empty
    end

    it 'drops the pre-prune measurement so the trigger sees the reclaimed size' do
      session.add_user('a' * 400)
      tool_round('t1', 'x' * 4000)
      session.record_stats(prompt_tokens: 50_000)
      session.record_prompt_tokens(50_000, session.chain.size)

      session.prune_spilled_results(3 => 'note')

      expect(session.context_used[:estimated]).to be(true)
      expect(session.context_used[:tokens]).to be < 50_000
      expect(session.context_current[:tokens]).to be < 50_000
    end

    it 'changes nothing when no slot was named' do
      session.add_user('go')
      session.record_stats(prompt_tokens: 100)

      expect(session.prune_spilled_results({})).to eq(0)
      expect(session.chain.size).to eq(2)
      expect(session.context_used).to eq(tokens: 100, estimated: false)
    end

    it 'refuses a slot that names a non-tool-result entry' do
      session.add_user('go')

      expect { session.prune_spilled_results(1 => 'x') }
        .to raise_error(ArgumentError, /not a tool result/)
    end
  end

  describe '#reset_stats (issue #108)' do
    it 'clears the last stats and reasoning' do
      session.add_user('hello')
      session.add_assistant('hi')
      session.record_stats(prompt_tokens: 9000, usage: {})
      session.record_reasoning('some thinking')

      session.reset_stats

      expect(session.instance_variable_get(:@last_stats)).to be_nil
      expect(session.last_reasoning).to be_nil
    end
  end

  describe '#context_pct' do
    before do
      session.add_user('hello')
      session.add_assistant('hi')
      session.record_stats(usage: { prompt_tokens: 60_000, total_tokens: 61_000 })
    end

    it 'returns the usage as a rounded percentage of the window' do
      expect(session.context_pct(65_536)).to eq(92)
    end

    it 'is nil when there is no conversation yet' do
      expect(described_class.new('sys', file_cache: SessionFileCache.new).context_pct(65_536)).to be_nil
    end

    it 'is nil for an invalid window size' do
      expect(session.context_pct(0)).to be_nil
    end

    it 'reports above 100% when usage exceeds the window (no clamping)' do
      session.record_stats(usage: { prompt_tokens: 200_000, total_tokens: 200_000 })
      expect(session.context_pct(65_536)).to eq(305)
    end
  end

  describe '#auto_compact_due?' do
    before do
      session.add_user('hello')
      session.add_assistant('hi')
      session.record_stats(usage: { prompt_tokens: 60_000, total_tokens: 61_000 })
    end

    it 'is due when usage reached the percentage threshold (no headroom reserve)' do
      expect(session.auto_compact_due?(65_536, 88)).to be(true)
    end

    it 'is not due below the threshold' do
      expect(session.auto_compact_due?(65_536, 99)).to be(false)
    end

    it 'can be disabled with a threshold above 100 and no headroom reserve' do
      expect(session.auto_compact_due?(65_536, 1000)).to be(false)
    end

    it 'is false when the window size is invalid' do
      expect(session.auto_compact_due?(0, 88)).to be(false)
    end
  end

  describe '#auto_compact_due? with reserved headroom (issue #151)' do
    before do
      session.add_user('hello')
      session.add_assistant('hi')
    end

    it 'fires at window - reserved_tokens even when below the percentage threshold' do
      # 65536 - 8192 = 57344 < 57500 used, while 88% (57672) would NOT trigger.
      session.record_stats(usage: { prompt_tokens: 57_500, total_tokens: 58_000 })

      expect(session.auto_compact_due?(65_536, 88)).to be(false)
      expect(session.auto_compact_due?(65_536, 88, reserved_tokens: 8_192)).to be(true)
    end

    it 'uses the LOWER of the two triggers (headroom wins when stricter)' do
      session.record_stats(usage: { prompt_tokens: 57_500, total_tokens: 58_000 })

      # 88% of 65536 = 57672 > 57500 (NOT due by percentage alone),
      # but window - 8192 = 57344 <= 57500 -> the headroom trigger wins.
      expect(session.auto_compact_due?(65_536, 88)).to be(false)
      expect(session.auto_compact_due?(65_536, 88, reserved_tokens: 8_192)).to be(true)
    end

    it 'a small window compacts proportionally earlier than a large one' do
      session.record_stats(usage: { prompt_tokens: 25_000, total_tokens: 25_500 })

      # 32K window: trigger = min(28836, 24576) = 24576 <= 25000 -> due.
      expect(session.auto_compact_due?(32_768, 88, reserved_tokens: 8_192)).to be(true)
      # Same usage on a 100K window: trigger = min(88000, 91808) = 88000
      # -> NOT due (issue #151: room for the summary grows with the window).
      expect(session.auto_compact_due?(100_000, 88, reserved_tokens: 8_192)).to be(false)
    end

    it 'ignores a non-positive reserved_tokens (percentage behavior only)' do
      # Below both triggers -> not due whether or not a reserve is passed.
      session.record_stats(usage: { prompt_tokens: 50_000, total_tokens: 50_500 })

      expect(session.auto_compact_due?(65_536, 88, reserved_tokens: 0)).to be(false)
    end
  end

  describe '#compact_trigger (issue #151)' do
    it 'returns the min of percentage trigger and window minus reserve' do
      expect(session.compact_trigger(65_536, 88, reserved_tokens: 8_192)).to eq(57_344)
      # Percentage below window - reserve: percentage wins.
      expect(session.compact_trigger(65_536, 50, reserved_tokens: 8_192)).to eq((65_536 * 0.5).ceil)
    end

    it 'falls back to the percentage trigger when the reserve covers the whole window' do
      # 100% of 4000 = 4000; a reserve of 10000 would leave no room at all,
      # so the (always valid) percentage trigger wins instead.
      expect(session.compact_trigger(4_000, 88, reserved_tokens: 10_000)).to eq(3520)
    end
  end

  describe '#add_note / #flush_notes (issue #138)' do
    def pending_notes(session)
      session.instance_variable_get(:@notes) || []
    end

    it 'buffers notes without touching the chain until flush' do
      size_before = session.chain.size

      session.add_note('granted read on lib/')

      expect(pending_notes(session)).to eq(['granted read on lib/'])
      expect(session.chain.size).to eq(size_before)
    end

    it 'flushes pending notes as system messages and clears the buffer' do
      session.add_note('fact one')
      session.add_note('fact two')

      session.flush_notes

      expect(pending_notes(session)).to be_empty
      expect(session.chain.to_h_array.last(2)).to eq(
        [{ role: 'system', content: 'Note: fact one' },
         { role: 'system', content: 'Note: fact two' }]
      )
    end

    it 'is a no-op when nothing is pending' do
      expect { session.flush_notes }.not_to change { session.chain.size }
    end

    it 'strips whitespace and ignores empty notes' do
      session.add_note('  spaced note  ')
      session.add_note('   ')

      expect(pending_notes(session)).to eq(['spaced note'])
    end

    it '#clear resets the pending buffer' do
      session.add_note('pending fact')

      session.clear

      expect(pending_notes(session)).to be_empty
    end

    it 'compact appends pending notes to the fresh chain so they survive' do
      10.times { |i| session.add_user("message #{i}") }
      session.add_note('granted write on tmp/')

      session.compact('a summary', recent_count: 6)

      expect(pending_notes(session)).to be_empty
      expect(session.chain.last.to_h)
        .to eq({ role: 'system', content: 'Note: granted write on tmp/' })
    end
  end

  # issue #139: the retained window is trimmed so it never begins with an
  # orphaned `tool` message. The committed chain never contains tool messages
  # in practice (this is a dead safety net today), but the trim must behave
  # correctly if it ever fires - including degrading gracefully to a bare
  # summary when the whole window is orphaned.
  describe '#compact retained-window trim (issue #139)' do
    it 'drops a leading tool message orphaned by the summary boundary' do
      session.add_user('one')
      session.add_assistant('two')
      session.chain.assistant_turn({ role: 'assistant', content: nil,
                                     tool_calls: [{ id: 't1', function: { name: 'x', id: 'x' } }] })
      session.chain.tool_result({ role: 'tool', tool_call_id: 't1', content: 'r1' })
      session.add_assistant('three')

      session.compact('summary', recent_count: 2)

      # The leading (orphaned) tool is trimmed; only the final reply is kept.
      expect(session.chain.map(&:content)).to eq(
        ['system prompt',
         "This is a summary of our previous conversation:\n\nsummary",
         'Understood. I have the context from our previous conversation. How can I help you continue?',
         'three']
      )
    end

    it 'skips an entirely orphaned window (the summary stands on its own)' do
      session.add_user('one')
      session.add_assistant('two')
      session.chain.tool_result({ role: 'tool', tool_call_id: 't1', content: 'r1' })
      session.chain.tool_result({ role: 'tool', tool_call_id: 't2', content: 'r2' })

      session.compact('summary', recent_count: 2)

      expect(session.chain.size).to eq(3)
    end
  end

  # issue #464: the system prompt is derived harness state (rebuilt every run),
  # not conversation content, so it is not persisted and a resume rebuilds it.
  describe '#to_h / #restore (issue #464)' do
    def round_trip(saved_from, new_prompt)
      saved = JSON.parse(JSON.generate(saved_from.to_h(FileList.new([], workdir: '.', logger: Logger.new(File::NULL)))),
                         symbolize_names: true)
      [saved, described_class.new(new_prompt, file_cache: SessionFileCache.new)
        .restore(saved, FileList.new([], workdir: ".", logger: Logger.new(File::NULL)))]
    end

    it 'does not store the system prompt in the serialized session' do
      session.add_user('hi')
      session.add_assistant('yo')
      saved, = round_trip(session, 'x')

      expect(saved).not_to have_key(:system_prompt)
      expect(saved[:messages].map { |m| m[:role] }).not_to include('system')
    end

    # The RECORD half on its own (issue #725): a writer of system.json needs the
    # identity, the digest cache and the access list, and must neither serialise
    # the part of the save the chain is (#650) nor read a chain a live worker is
    # appending to.
    it 'chain: false leaves the message array out and keeps the record keys' do
      session.add_user('hi')
      session.add_assistant('yo')
      file_list = FileList.new([], workdir: '.', logger: Logger.new(File::NULL))

      record = session.to_h(file_list, chain: false)

      expect(record).not_to have_key(:messages)
      expect(record[:version]).to eq(1)
      expect(record[:created_at]).to eq(session.created_at.iso8601)
      expect(record[:workdir]).to eq(file_list.workdir)
      expect(record[Session::FILE_CACHE_KEY]).to eq({})
      expect(record[:access].keys).to eq(%i[both read write delete])
      # The full form still carries the chain - the job's own writer needs it.
      expect(session.to_h(file_list)[:messages].map { |m| m[:role] }).to eq(%w[user assistant])
    end

    it 'a resumed chain starts with the rebuilt prompt, not the saved one' do
      session.add_user('hi')
      session.add_assistant('yo')
      _saved, restored = round_trip(session, 'rebuilt prompt')

      expect(restored.system_prompt).to eq('rebuilt prompt')
      expect(restored.chain.first.to_h).to eq({ role: 'system', content: 'rebuilt prompt' })
      expect(restored.chain.map(&:role)).to eq(%w[system user assistant])
    end

    it 'ignores a legacy stored prompt (a pre-#464 file carrying system_prompt)' do
      legacy = { created_at: Time.now.iso8601, system_prompt: 'OLD',
                 messages: [{ role: 'system', content: 'OLD' },
                            { role: 'user', content: 'a' }] }
      restored = described_class.new('rebuilt prompt', file_cache: SessionFileCache.new)
                                .restore(legacy, FileList.new([], workdir: '.', logger: Logger.new(File::NULL)))

      expect(restored.system_prompt).to eq('rebuilt prompt')
      expect(restored.chain.map(&:content)).to eq(['rebuilt prompt', 'a'])
    end
  end

  # The grants a resume gets are the ones the RECORD names. A job's own file
  # carries none - system.json does - so restoring one must leave the caller's
  # list alone instead of clearing it into nothing (an ACP session/load hands a
  # job's own record to a job that shares the run's file list).
  describe '#restore and the access grants' do
    around do |example|
      Dir.mktmpdir('session-spec') { |dir| @workdir = dir; example.run }
    end

    let(:probe) { File.join(@workdir, 'a.txt') }

    def restore_into(record)
      list = FileList.new([], workdir: @workdir, logger: Logger.new(File::NULL))
      list.add_dir(@workdir, :rw)
      described_class.new('sys', file_cache: SessionFileCache.new).restore(record, list)
      list
    end

    it 'leaves the list alone when the record names no access' do
      expect(restore_into(messages: []).readable?(probe)).to be(true)
    end

    it 'replaces the list when the record names one elsewhere' do
      record = { access: { write: { dirs: [Dir.pwd] } } }

      expect(restore_into(record).readable?(probe)).to be(false)
    end

    it 'clears to nothing when the record names an access that grants nothing' do
      expect(restore_into(access: {}).readable?(probe)).to be(false)
    end
  end

  # issue #208: the session is the working chain, so a turn that died
  # mid-loop ends on a `tool` result or on an assistant message with
  # unanswered tool_calls. /retry must be able to resume from all of those
  # shapes (before it only recognized a trailing user prompt and lost the
  # tool trail - "give continue and figure it out yourself").
  describe '#pending? (issue #208)' do
    it 'is false for a bare system prompt' do
      expect(session.pending?).to be(false)
    end

    it 'is true for an unanswered user prompt' do
      session.add_user('do the thing')
      expect(session.pending?).to be(true)
    end

    it 'is false once the assistant replied (nothing to retry)' do
      session.add_user('do the thing')
      session.add_assistant('done')
      expect(session.pending?).to be(false)
    end

    it 'is true when a turn died on a tool result (mid-loop failure)' do
      session.add_user('do the thing')
      session.add_assistant_message(
        { role: 'assistant', content: nil,
          tool_calls: [{ id: 't1', function: { name: 'file.read', arguments: '{}' } }] }
      )
      session.chain.tool_result({ role: 'tool', tool_call_id: 't1', content: 'sha256: abc' })
      expect(session.pending?).to be(true)
    end

    it 'is true when the chain ends on an assistant message with unanswered tool_calls' do
      session.add_user('do the thing')
      session.add_assistant_message(
        { role: 'assistant', content: nil,
          tool_calls: [{ id: 't1', function: { name: 'file.read', arguments: '{}' } }] }
      )
      expect(session.pending?).to be(true)
    end

    it 'is false for an assistant message with NO tool_calls' do
      session.add_user('do the thing')
      session.chain.assistant(nil)
      expect(session.pending?).to be(false)
    end
  end

  # issue #792: a round appends its tool results as the batch runs, so a round
  # that unwound mid-batch leaves calls with no result beside them. The chain that
  # is sent has to answer every call it asks about, and a chain the user has moved
  # on from has to be answered IN PLACE - a tool message after a user message is
  # the shape the server rejects anyway.
  describe '#unanswered_tool_calls / #close_unanswered_calls (issue #792)' do
    # The three notes a caller hands the chain (#813); these specs only need to
    # tell them apart.
    let(:notes) { { ran: 'RAN', skipped: 'SKIPPED', unknown: 'UNKNOWN' } }

    def assistant_batch(ids)
      calls = ids.map { |id| { id:, function: { name: 'file.read', arguments: '{}' } } }
      session.add_user('do the thing')
      session.add_assistant_message(
        { role: 'assistant', content: nil, tool_calls: calls }
      )
    end

    def result_for(id)
      session.chain.tool_result({ role: 'tool', tool_call_id: id, content: 'sha256: abc' })
    end

    def shape
      session.chain.map do |m|
        m.is_a?(Chain::ToolResult) ? "tool:#{m.tool_call_id}" : m.role
      end
    end

    # The notes the repair wrote, in call order.
    def closed_notes
      session.chain.filter_map { |m| m.content if m.is_a?(Chain::ToolResult) }
    end

    it 'names the calls of a batch that stopped mid-way' do
      assistant_batch(%w[t1 t2])
      result_for('t1')

      expect(session.unanswered_tool_calls.map { |c| c[:id] }).to eq(%w[t2])
    end

    it 'names nothing when every call has its result' do
      assistant_batch(%w[t1 t2])
      result_for('t1')
      result_for('t2')

      expect(session.unanswered_tool_calls).to be_empty
    end

    it 'closes a batch that stopped mid-way, in call order' do
      assistant_batch(%w[t1 t2 t3])
      result_for('t1')

      expect(session.close_unanswered_calls(notes: notes)).to eq(2)
      expect(shape).to eq(%w[system user assistant tool:t1 tool:t2 tool:t3])
    end

    it 'inserts the result beside its own call when the chain moved on' do
      assistant_batch(%w[t1 t2])
      result_for('t1')
      session.add_user('never mind')

      expect(session.close_unanswered_calls(notes: notes)).to eq(1)
      expect(shape).to eq(%w[system user assistant tool:t1 tool:t2 user])
    end

    it 'closes an older interrupted round and the newest one in one pass' do
      assistant_batch(%w[t1])
      result_for('t1')
      assistant_batch(%w[t2 t3])

      expect(session.close_unanswered_calls(notes: notes)).to eq(2)
      expect(shape).to eq(%w[system user assistant tool:t1 user assistant tool:t2 tool:t3])
    end

    # A result can only FOLLOW its call, so the answered ids are read from after
    # the batch: an earlier batch's result must not stand in for a later call that
    # reuses its id, and the result belongs beside the batch that asked it.
    it 'does not let an earlier batch answer a later call reusing its id' do
      assistant_batch(%w[call_0])
      result_for('call_0')
      assistant_batch(%w[call_0])

      expect(session.close_unanswered_calls(notes: notes)).to eq(1)
      expect(shape).to eq(%w[system user assistant tool:call_0 user assistant tool:call_0])
    end

    it 'closes nothing on a chain that is already answered' do
      assistant_batch(%w[t1])
      result_for('t1')

      expect(session.close_unanswered_calls(notes: notes)).to eq(0)
      expect(session.chain.size).to eq(4)
    end

    it 'answers a closed call with the note its record earns' do
      assistant_batch(%w[t1])

      session.close_unanswered_calls(notes: notes, started: %w[t1])

      expect(session.chain.last.to_h).to eq(
        role: 'tool', tool_call_id: 't1', content: 'RAN'
      )
    end

    # issue #813: "did this call run?" is not one answer. The runner's record names
    # the call it began and never got a result for, so THAT call ran and the rest of
    # the batch it began never reached a tool.
    it 'answers the call the runner had started as one that ran' do
      assistant_batch(%w[t1 t2])

      session.close_unanswered_calls(notes: notes, started: %w[t2])

      expect(closed_notes).to eq(%w[SKIPPED RAN])
    end

    # A record with nothing in it - a restore, a hard kill - says nothing about
    # which call ran, so no call may be answered "not run".
    it 'claims nothing when nothing records which call ran' do
      assistant_batch(%w[t1 t2])

      session.close_unanswered_calls(notes: notes)

      expect(closed_notes).to eq(%w[UNKNOWN UNKNOWN])
    end
  end

  # issue #251: /session reports the server-side performance of the last
  # request when the server measured it, and says nothing when it did not.
  # #474: #summary returns structured {field:, value:} rows (read by /session as
  # a :table). The last-request performance is one row, not a fused line, so the
  # pin reads the value of the 'Last request' row.
  describe '#summary as structured rows' do
    def value_for(rows, field)
      rows.find { |row| row[:field] == field }&.dig(:value)
    end

    # The log file is a fact of the run's locator (issue #786): Session owns no
    # path knowledge, so with no argument there is no row.
    it 'shows no log-file row unless the caller supplies one' do
      session.add_user('go')

      expect(value_for(session.summary, 'Log file')).to be_nil
    end

    it 'shows the log file the caller supplied' do
      session.add_user('go')

      expect(value_for(session.summary(log_file: '.harness/logs/x-harness.log'), 'Log file'))
        .to eq('.harness/logs/x-harness.log')
    end

    # The session id is a run fact the CALLER passes in - Session owns no id, so
    # with no argument there is no row (the run's locator supplies it for /session).
    it 'shows no session-id row unless the caller supplies an id' do
      session.add_user('go')

      expect(value_for(session.summary, 'Session id')).to be_nil
    end

    it 'shows the session id the caller supplied' do
      session.add_user('go')

      expect(value_for(session.summary(session_id: 'sess-9be7'), 'Session id')).to eq('sess-9be7')
    end

    # The tag is a run fact the caller passes in (issue #670); Session carries no
    # label of its own, so with no argument there is no row.
    it 'shows no tag row unless the caller supplies a tag' do
      session.add_user('go')

      expect(value_for(session.summary, 'Tag')).to be_nil
    end

    it 'shows the tag the caller supplied' do
      session.add_user('go')

      expect(value_for(session.summary(tag: 'auth-refactor'), 'Tag')).to eq('auth-refactor')
    end

    it 'names the cache depth and the rates in the last-request row' do
      session.add_user('go')
      session.add_assistant('done')
      session.record_stats(
        elapsed_seconds: 4.2, iterations: 2,
        usage: { prompt_tokens: 1000, completion_tokens: 50, total_tokens: 1050 },
        prompt_tokens: 1000,
        performance: { cached_tokens: 768, prompt_eval_ms: 1160.0, eval_ms: 1310.2,
                       prompt_tokens: 1000, completion_tokens: 50 }
      )

      value = value_for(session.summary, 'Last request')
      expect(value).to include('768 cached')
      expect(value).to include('prompt 200 tok/s')
      expect(value).to include('gen 38.2 tok/s')
    end

    it 'adds no performance part when the server reported none' do
      session.add_user('go')
      session.add_assistant('done')
      session.record_stats(usage: { prompt_tokens: 10, total_tokens: 15 }, prompt_tokens: 10)

      value = value_for(session.summary, 'Last request')
      expect(value).not_to include('tok/s')
      expect(value).not_to include('cached')
    end

    # The performance is session state: it is saved in last_stats, so /session
    # after a resume still reports the last MEASURED turn (a JSON round trip
    # keys it back to symbols, which is the form performance_parts reads).
    it 'survives the save/resume round trip' do
      session.add_user('go')
      session.add_assistant('done')
      session.record_stats(
        elapsed_seconds: 4.2, iterations: 1,
        usage: { prompt_tokens: 1000, completion_tokens: 50, total_tokens: 1050 },
        prompt_tokens: 1000,
        performance: { cached_tokens: 768, eval_ms: 1310.2, completion_tokens: 50 }
      )
      workdir = Dir.mktmpdir('session-spec')
      begin
        saved = JSON.parse(JSON.generate(session.to_h(FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)))),
                           symbolize_names: true)
        restored = described_class.new('sys', file_cache: SessionFileCache.new).restore(saved, FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)))
      ensure
        FileUtils.remove_entry(workdir)
      end

      value = value_for(restored.summary, 'Last request')
      expect(value).to include('768 cached')
      expect(value).to include('gen 38.2 tok/s')
    end

    it 'says nothing for a session saved before this feature (no performance key)' do
      saved = JSON.parse(JSON.generate(
        { last_stats: { elapsed_seconds: 1.0, iterations: 1,
                        usage: { prompt_tokens: 10, total_tokens: 15 },
                        prompt_tokens: 10 },
          created_at: Time.now.iso8601,
          messages:   [{ role: 'system' }, { role: 'user', content: 'go' }] }
      ), symbolize_names: true)
      restored = described_class.new('sys', file_cache: SessionFileCache.new).restore(saved, FileList.new([], workdir: Dir.mktmpdir, logger: Logger.new(File::NULL)))

      expect(value_for(restored.summary, 'Last request')).not_to include('tok/s')
    end
  end
end
