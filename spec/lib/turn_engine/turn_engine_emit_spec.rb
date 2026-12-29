# frozen_string_literal: true

require_relative 'turn_engine_spec_support'

RSpec.describe TurnEngine, 'emit and tool-execution display (issues #131, #40, #138, #36)' do
  include TurnEngineSpecSupport

  describe '#user_note / call_llm mid-turn note injection (issue #36)' do
    let(:turn_engine) { build_turn_engine_with_responses }

    # A steering submit is a :submit event on the job the turn runs on; the
    # turn claims it at its own request boundary (SessionManager#take_held_notes).
    def held_note_job(turn_engine, text)
      JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :main).tap do |job|
        job.submit(text)
        turn_engine.session_manager.owner_job = job
      end
    end

    it 'injects a pending note into the chain before the next LLM call' do
      turn_engine.session.add_user('original prompt')
      held_note_job(turn_engine, 'steer left')

      turn_engine.call_llm

      sent = turn_engine.client.calls.first
      expect(sent.last).to eq({ role: 'user', content: 'User note (mid-turn): steer left' })
    end

    it 'hands injected notes to the caller list and clears the pending slot' do
      turn_engine.session.add_user('original prompt')
      held_note_job(turn_engine, 'steer left')

      notes = []
      turn_engine.call_llm(notes: notes)

      expect(notes).to eq(['steer left'])
      # issue #208: the note committed into the SESSION directly (it is in
      # the chain now), and a second turn sends that chain - nothing is
      # replayed or double-appended.
      expect(turn_engine.session.chain.map { |m| m.content.to_s })
        .to include('User note (mid-turn): steer left')
      expect(turn_engine.session.pending?).to be(false)
      turn_engine.session.add_user('next prompt')
      turn_engine.call_llm

      second = turn_engine.client.calls.last
      notes = second.select { |m| m[:content].to_s == 'User note (mid-turn): steer left' }
      expect(notes.size).to eq(1)
    end

    it 'ignores blank notes (the setter clears the slot)' do
      # The input path never posts a blank submit: an empty line is not a note.
      held = JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :main)
      turn_engine.session_manager.owner_job = held
      turn_engine.session.add_user('original prompt')
      notes = []
      turn_engine.call_llm(notes: notes)

      sent = turn_engine.client.calls.first
      expect(sent.map { |m| m[:content].to_s }).not_to include('User note (mid-turn):')
      expect(notes).to be_empty
    end

    it 'keeps only the LATEST pending note (single slot in flight)' do
      # The user corrects their course mid-turn: the second line replaces
      # the first, so the model sees only the latest steering.
      turn_engine.session.add_user('original prompt')
      held_note_job(turn_engine, 'no - use python')

      notes = []
      turn_engine.call_llm(notes: notes)

      sent = turn_engine.client.calls.first
      # Restrict to user messages: the built-in system prompt itself
      # documents the "User note (mid-turn):" prefix, so a substring match
      # over the whole chain would also catch the system message.
      injected = sent.select { |m| m[:role] == 'user' && m[:content].to_s.include?('User note (mid-turn):') }
      expect(injected).to eq([{ role: 'user', content: 'User note (mid-turn): no - use python' }])
      expect(notes).to eq(['no - use python'])
      expect(turn_engine.session.pending?).to be(false) # final reply committed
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
    def late_note_turn_engine
      h = build_turn_engine_with_responses([{ content: 'the final answer' }])
      client = h.client
      client.after_call = -> { held_note_job(h, 'use ruby instead') }
      [h, client]
    end

    it 'does not inject a note that arrives while the final answer is being produced' do
      turn_engine, = late_note_turn_engine
      # The note landed after that request had left, so it could not steer it.
      expect(turn_engine.call_llm[:content]).to eq('the final answer')

      sent = turn_engine.client.calls.first
      notes = sent.select { |m| m[:role] == 'user' && m[:content].to_s.include?('User note (mid-turn):') }
      expect(notes).to be_empty
      # The note is not smuggled into that turn's chain as a phantom mid-turn
      # note; the only request call_llm makes is the one it landed during.
      expect(turn_engine.client.calls.size).to eq(1)
    end

    it 'leaves the "sent to model" ack when the note WAS injected' do
      task = emit_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      begin
        turn_engine.session.add_user('original prompt')
        held_note_job(turn_engine, 'steer left')
        turn_engine.call_llm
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
        turn_engine.session.add_user('original prompt')
        turn_engine.call_llm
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
          expect(turn_engine.report_discarded_note(nil)).to be_nil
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
          turn_engine.report_discarded_note('stale steering')
        ensure
          Thread.current[:harness_worker] = old_current
        end

        line = drained_status_events(task).first[:content]
        expect(line).to include('left over from your previous turn')
        # issue #450: the leftover line names WHICH note too.
        expect(line).to include('stale steering')
        expect(File.read(turn_engine.locator.session_log_path))
          .to include('user mid-turn note discarded (leftover): stale steering')
      end

      # A message another agent sent is not the user's line: the line says what
      # was missed and never asks the user to resend it.
      it 'a peer message nobody read is stated as a peer message' do
        task = emit_task
        old_current = Thread.current[:harness_worker]
        Thread.current[:harness_worker] = task
        begin
          turn_engine.report_unread_peer_message('Message from another agent (job #7): 32')
        ensure
          Thread.current[:harness_worker] = old_current
        end

        event = drained_status_events(task).first
        expect(event[:origin]).to eq('agent')
        expect(event[:content]).to include('another agent')
        expect(event[:content]).not_to include('Send it again')
        expect(File.read(turn_engine.locator.session_log_path))
          .to include('peer message unread (leftover)')
      end

      it 'a submit a dead turn left held is dropped and reported by the next prompt' do
        held_note_job(turn_engine, 'stale steering')
        task = emit_task
        old_current = Thread.current[:harness_worker]
        Thread.current[:harness_worker] = task
        begin
          turn_engine.session_manager.run_prompt('next prompt')
        ensure
          Thread.current[:harness_worker] = old_current
        end

        line = drained_status_events(task).first[:content]
        expect(line).to include('stale steering')
        turn_engine.call_llm
        expect(turn_engine.client.calls.last.map { |m| m[:content].to_s })
          .not_to include(a_string_including('stale steering'))
      end
    end

    it 'shows a console ack that the note was sent to the model (issue #198)' do
      task = emit_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      begin
        turn_engine.session.add_user('original prompt')
        held_note_job(turn_engine, 'steer left')
        turn_engine.call_llm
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
        turn_engine.session.add_user('original prompt')
        turn_engine.call_llm
      ensure
        Thread.current[:harness_worker] = old_current
      end

      expect(drained_lines(task)).not_to include('sent to model')
    end
  end

end

