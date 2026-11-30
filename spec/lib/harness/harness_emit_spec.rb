# frozen_string_literal: true

require_relative 'harness_spec_support'

RSpec.describe Harness, 'emit and tool-execution display (issues #131, #40, #138, #36)' do
  include HarnessSpecSupport

  describe '#user_note / call_llm mid-turn note injection (issue #36)' do
    let(:harness) { build_harness_with_responses }

    # A steering submit is a :submit event on the job the turn runs on; the
    # turn claims it at its own request boundary (SessionManager#take_held_notes).
    def held_note_job(harness, text)
      JobRegistry.new.add_job(kind: :main).tap do |job|
        job.submit(text)
        harness.session_manager.owner_job = job
      end
    end

    it 'injects a pending note into the chain before the next LLM call' do
      harness.session.add_user('original prompt')
      held_note_job(harness, 'steer left')

      harness.call_llm

      sent = harness.client.calls.first
      expect(sent.last).to eq({ role: 'user', content: 'User note (mid-turn): steer left' })
    end

    it 'hands injected notes to the caller list and clears the pending slot' do
      harness.session.add_user('original prompt')
      held_note_job(harness, 'steer left')

      notes = []
      harness.call_llm(notes: notes)

      expect(notes).to eq(['steer left'])
      # issue #208: the note committed into the SESSION directly (it is in
      # the chain now), and a second turn sends that chain - nothing is
      # replayed or double-appended.
      expect(harness.session.messages.map { |m| m[:content].to_s })
        .to include('User note (mid-turn): steer left')
      expect(harness.session.pending?).to be(false)
      harness.session.add_user('next prompt')
      harness.call_llm

      second = harness.client.calls.last
      notes = second.select { |m| m[:content].to_s == 'User note (mid-turn): steer left' }
      expect(notes.size).to eq(1)
    end

    it 'ignores blank notes (the setter clears the slot)' do
      # The input path never posts a blank submit: an empty line is not a note.
      held = JobRegistry.new.add_job(kind: :main)
      harness.session_manager.owner_job = held
      harness.session.add_user('original prompt')
      notes = []
      harness.call_llm(notes: notes)

      sent = harness.client.calls.first
      expect(sent.map { |m| m[:content].to_s }).not_to include('User note (mid-turn):')
      expect(notes).to be_empty
    end

    it 'keeps only the LATEST pending note (single slot in flight)' do
      # The user corrects their course mid-turn: the second line replaces
      # the first, so the model sees only the latest steering.
      harness.session.add_user('original prompt')
      held_note_job(harness, 'no - use python')

      notes = []
      harness.call_llm(notes: notes)

      sent = harness.client.calls.first
      # Restrict to user messages: the built-in system prompt itself
      # documents the "User note (mid-turn):" prefix, so a substring match
      # over the whole chain would also catch the system message.
      injected = sent.select { |m| m[:role] == 'user' && m[:content].to_s.include?('User note (mid-turn):') }
      expect(injected).to eq([{ role: 'user', content: 'User note (mid-turn): no - use python' }])
      expect(notes).to eq(['no - use python'])
      expect(harness.session.pending?).to be(false) # final reply committed
    end

    # A note typed WHILE the final answer's request is in flight cannot steer
    # that answer any more. It is not kept as a phantom mid-turn note for a
    # later turn either: the NEXT prompt discards it with a :leftover warn
    # (SessionManager#run_prompt), and the user resends it if they still mean
    # it. These examples drive the turn directly, so the held-note claim at a
    # request boundary is the worker_spec's to prove.
    def drained_status_events(task)
      events = []
      loop do
        m = task.poll(0)
        break unless m
        events << m
      end
      events.select { |m| m[:type].to_s.start_with?('status_') }
    end

    # The note lands while the final answer's request is in flight: exactly
    # the race the issue describes. A plain call_llm never re-asks for a note
    # it cannot apply to that answer.
    def late_note_harness
      h = build_harness_with_responses([{ content: 'the final answer' }])
      client = h.client
      client.after_call = -> { held_note_job(h, 'use ruby instead') }
      [h, client]
    end

    it 'does not inject a note that arrives while the final answer is being produced' do
      harness, = late_note_harness
      # The note landed after that request had left, so it could not steer it.
      expect(harness.call_llm[:content]).to eq('the final answer')

      sent = harness.client.calls.first
      notes = sent.select { |m| m[:role] == 'user' && m[:content].to_s.include?('User note (mid-turn):') }
      expect(notes).to be_empty
      # The note is not smuggled into that turn's chain as a phantom mid-turn
      # note; the only request call_llm makes is the one it landed during.
      expect(harness.client.calls.size).to eq(1)
    end

    it 'leaves the "sent to model" ack when the note WAS injected' do
      task = emit_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      begin
        harness.session.add_user('original prompt')
        held_note_job(harness, 'steer left')
        harness.call_llm
      ensure
        Thread.current[:harness_worker] = old_current
      end

      expect(drained_status_events(task).map { |m| m[:content] })
        .not_to include(a_string_matching(/too late/))
    end

    it 'says nothing when no note is pending at the final answer' do
      task = emit_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      begin
        harness.session.add_user('original prompt')
        harness.call_llm
      ensure
        Thread.current[:harness_worker] = old_current
      end

      expect(drained_status_events(task).select { |m| m[:origin] == 'note' }).to be_empty
    end

    describe 'a held submit the previous turn never claimed (issue #430)' do
      it 'returns nil and emits nothing when nothing is pending' do
        task = emit_task
        old_current = Thread.current[:harness_worker]
        Thread.current[:harness_worker] = task
        begin
          expect(harness.report_discarded_note(nil)).to be_nil
        ensure
          Thread.current[:harness_worker] = old_current
        end

        expect(drained_status_events(task)).to be_empty
      end

      it 'names the leftover case and which note it was' do
        task = emit_task
        old_current = Thread.current[:harness_worker]
        Thread.current[:harness_worker] = task
        begin
          harness.report_discarded_note('stale steering')
        ensure
          Thread.current[:harness_worker] = old_current
        end

        line = drained_status_events(task).first[:content]
        expect(line).to include('left over from your previous turn')
        # issue #450: the leftover line names WHICH note too.
        expect(line).to include('stale steering')
        expect(File.read(harness.locator.session_log_path))
          .to include('user mid-turn note discarded (leftover): stale steering')
      end

      it 'a submit a dead turn left held is dropped and reported by the next prompt' do
        held_note_job(harness, 'stale steering')
        task = emit_task
        old_current = Thread.current[:harness_worker]
        Thread.current[:harness_worker] = task
        begin
          harness.session_manager.run_prompt('next prompt')
        ensure
          Thread.current[:harness_worker] = old_current
        end

        line = drained_status_events(task).first[:content]
        expect(line).to include('stale steering')
        harness.call_llm
        expect(harness.client.calls.last.map { |m| m[:content].to_s })
          .not_to include(a_string_including('stale steering'))
      end
    end

    it 'shows a console ack that the note was sent to the model (issue #198)' do
      task = emit_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      begin
        harness.session.add_user('original prompt')
        held_note_job(harness, 'steer left')
        harness.call_llm
      ensure
        Thread.current[:harness_worker] = old_current
      end

      # The ack is a STATUS event: content is the message, the bracket label
      # is the origin and UI::Renderer supplies the indent and the bracket.
      expect(drained_lines(task)).to include('sent to model')
    end

    it 'shows no "sent to model" ack when there is no note' do
      task = emit_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      begin
        harness.session.add_user('original prompt')
        harness.call_llm
      ensure
        Thread.current[:harness_worker] = old_current
      end

      expect(drained_lines(task)).not_to include('sent to model')
    end
  end

  # issue #548 F: a save request flips a flag; the AGENT saves its own chain at the
  # next tool-loop iteration (on the job's own thread), never read by another thread.
  describe '#request_save (async job self-save)' do
    let(:harness) { build_harness_with_responses }

    def counted_saves(harness)
      sm   = harness.session_manager
      hits = 0
      allow(sm).to receive(:save_job_session).and_wrap_original do |orig|
        hits += 1
        orig.call
      end
      [sm, -> { hits }]
    end

    it 'flags a pending save on request and clears it after consumption' do
      harness.session.add_user('prompt')
      expect(harness.save_requested?).to be(false)

      harness.request_save
      expect(harness.save_requested?).to be(true)

      harness.call_llm # the flag is consumed at the iteration top
      expect(harness.save_requested?).to be(false)
    end

    it 'persists the agent own chain when the request is consumed' do
      harness.session.add_user('prompt')
      _sm, hits = counted_saves(harness)

      harness.request_save
      harness.call_llm

      expect(hits.call).to eq(1)
    end

    it 'does not save when no request was posted (no idle churn)' do
      harness.session.add_user('prompt')

      harness.call_llm

      expect(harness.save_requested?).to be(false)
    end
  end

end

