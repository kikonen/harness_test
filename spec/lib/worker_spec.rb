# frozen_string_literal: true

require 'logger'
require 'worker'
require 'turn_engine'
require 'job_registry'
require 'ui/spinner'
require 'stringio'

RSpec.describe Worker do
  # attach_turn_engine wires the job's session manager, so a stand-in engine answers
  # one. The specs below prepare the worker with an engine of their OWN (the one
  # whose writes they assert); this is only the job's half of the wiring.
  def bare_turn_engine
    manager = Object.new
    manager.define_singleton_method(:owner_job=) { |_job| nil }
    Object.new.tap do |h|
      h.define_singleton_method(:session_manager) { manager }
    end
  end

  def drain_outbox(task)
    events = []
    loop do
      msg = task.poll(0)
      break unless msg
      events << msg
    end
    events
  end

  # A worker thread runs on its own cadence (a 0.1s poll), so a spec that reads
  # what the thread did to its queue has to wait it out - bounded, so a shape
  # that never happens fails the spec instead of hanging it.
  def wait_for(timeout = 2.0)
    deadline = Time.now + timeout
    loop do
      return true if yield
      return false if Time.now > deadline

      sleep 0.02
    end
  end

  # A worker always runs on a registry + job (#286): the run's registry is its
  # executor and the home of the run record. These stand-ins build the smallest
  # real one (a single main job) so every Worker here is a genuine registry task.
  def new_task
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    job = registry.add_job(kind: :main)
    Worker.new(registry:, job:, logger: Logger.new(File::NULL))
  end

  # A worker has no turn block of its own (#286 step 4): a round is a QUEUED
  # EVENT. The block rides inside a :compact event - the sender-owned block
  # kind - so a spec round runs exactly what it states instead of reaching
  # through the engine's session_manager.
  def round(task, kind: :compact, &block)
    task.submit_block(kind:, block:)
    task
  end

  # A round the user named (/compact, /retry) has no work of its own to
  # announce, so the round states its own wait before the block runs. Without
  # it such a round runs with NO spinner at all: the loop's bare default only
  # ever shows on a tick whose inbox is already empty.
  describe 'the round announcement (a round names its own wait)' do
    PROMPT_ENGINE = Class.new do
      def session_manager
        Class.new { def run_prompt = nil }.new
      end
    end.new

    def first_event(kind)
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job = registry.add_job(kind: :main)
      task = Worker.new(registry:, job:, logger: Logger.new(File::NULL))
      task.prepare(turn_engine: PROMPT_ENGINE)
      if kind == :submit
        task.submit_prompt('go')
      else
        task.submit_block(kind: kind, block: -> { nil })
      end
      task.start
      100.times do
        event = registry.poll(0.1)
        return event if event
      end
      nil
    end

    it 'a :compact round announces the compaction it is doing' do
      event = first_event(:compact)

      expect(event[:type]).to eq(:spinner_detail)
      expect(event[:origin]).to eq(:worker)
      expect(event[:content]).to eq(message: 'Compacting session')
    end

    it 'a :retry round announces the re-send it is doing' do
      event = first_event(:retry)

      expect(event[:type]).to eq(:spinner_detail)
      expect(event[:content]).to eq(message: 'Re-sending the message chain')
    end

    it 'a :submit turn keeps the loop default wording' do
      event = first_event(:submit)

      expect(event[:type]).to eq(:spinner_detail)
      expect(event[:content]).to eq(message: Worker::DEFAULT_ROUND_MESSAGE)
    end
  end

  describe 'push_event (single event queue)' do
    it 'delivers messages to the outbox in order' do
      task = new_task
      round(task) do
        Worker.current.push_event(type: :output, origin: :turn_engine, content: 'hello')
        Worker.current.push_event(type: :stats, origin: :turn_engine, content: '3 iterations')
      end
      task.start

      sleep 0.1 # let the thread start and push its events before draining
      messages = drain_outbox(task)

      # The round announces its own wait first (its spinner message), then the
      # block's own events, then the round's :done.
      expect(messages.map { |m| m[:type] }).to eq(%i[spinner_detail output stats done])
      expect(messages[1][:content]).to eq('hello')
      expect(messages[2][:content]).to eq('3 iterations')
    end

    it 'delivers a :done message when the block completes' do
      task = round(new_task) { |_t| }
      task.start

      msg = nil
      20.times do
        msg = task.poll(0.5)
        break if msg && msg[:type] == :done
      end
      expect(msg[:type]).to eq(:done)
    end
  end

  describe 'request / respond' do
    it 'blocks the task thread until the main thread responds' do
      task = new_task
      round(task) do
        reply = Worker.current.request(:test_request, key: 'value')
        # After unblock, push the received value for verification
        Worker.current.push_event(type: :result, origin: :task, content: reply)
      end
      task.start

      # Poll for the request message
      msg = nil
      20.times do
        msg = task.poll(0.5)
        break if msg && msg[:type] == :__request__
      end

      expect(msg).to be_a(Hash)
      expect(msg[:type]).to eq(:__request__)
      expect(msg[:kind]).to eq(:test_request)
      expect(msg[:key]).to eq('value')

      # Respond to unblock the task thread
      task.respond('the_answer')

      # Now poll for the result (pushed after unblock)
      result_msg = nil
      20.times do
        m = task.poll(0.5)
        next if m.nil?

        result_msg = m if m[:type] == :result
        break if m[:type] == :done
      end

      expect(result_msg[:content]).to eq('the_answer')
    end

    # issue #792: a worker blocked HERE acts on nothing, so a :save ask the run
    # posts meanwhile waits in the staged window until the reply returns - and a
    # dialog waits on a human, so that wait is unbounded. The chain goes to disk
    # before the wait, and nothing appends while it waits (the turn loop is
    # suspended in this call), so that one write is the round's whole record.
    it 'writes the job session before it blocks on the reply' do
      task = nil
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job = registry.add_job(kind: :main)
      saves = []
      manager = Object.new
      manager.define_singleton_method(:save_job_session) { saves << :save; true }
      turn_engine = Object.new
      turn_engine.define_singleton_method(:session_manager) { manager }
      task = Worker.new(registry:, job:, logger: Logger.new(File::NULL)).prepare(turn_engine:)
      round(task) { Worker.current.request(:dialog) }
      task.start

      msg = nil
      20.times do
        msg = task.poll(0.5)
        break if msg && msg[:type] == :__request__
      end

      # The ask is on the outbox, so the write that precedes it has landed.
      expect(msg[:type]).to eq(:__request__)
      expect(saves).to eq([:save])

      task.respond('ok')
    ensure
      task&.stop(0.5)
    end

    it 'captures the error when task is stopped while waiting' do
      task = new_task
      round(task) do
        Worker.current.request(:forever) # will never be responded to
      end
      task.start

      # Wait for the request to arrive in the outbox
      msg = nil
      20.times do
        msg = task.poll(0.5)
        break if msg && msg[:type] == :__request__
      end
      expect(msg[:type]).to eq(:__request__)

      # Stop the task: sends STOP to inbox, unblocking the pending request
      task.stop(2)

      # Drain remaining messages (the rescue in start ensures :error_ctrl + :done)
      got_done = false
      20.times do
        m = task.poll(0.5)
        break if m.nil?

        got_done = true if m[:type] == :done
        break if got_done
      end
      expect(got_done).to be(true)
    end

    # issue #424: a submit that already sits in the job's queue (typed earlier
    # in the turn, before the dialog opened) must NOT be mistaken for the
    # request's answer. A dedicated per-request reply channel keeps the answer
    # apart from queue-resident submits, so the request gets the real answer.
    it 'does not consume a queued submit as the answer' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main     = registry.add_job(kind: :main)
      # The submit lands in the queue BEFORE the request is posted.
      main.submit('a steering note')

      # A request writes the job's session before it blocks (#792), so the
      # stand-in answers the one call a real SessionManager gets.
      turn_engine = Class.new do
        def logger = Logger.new(File::NULL)
        def session_manager = Class.new { def save_job_session = nil }.new
      end.new
      task = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
      task.prepare(turn_engine:)
      round(task) do
        Worker.current.push_event(type: :result, origin: :task, content: Worker.current.request(:dialog))
      end
      task.start

      msg = nil
      20.times { msg = task.poll(0.5); break if msg && msg[:type] == :__request__ }
      expect(msg[:type]).to eq(:__request__)

      task.respond(:allow)

      answer = nil
      20.times do
        m = task.poll(0.5)
        next if m.nil?

        answer = m[:content] if m[:type] == :result
        break if m[:type] == :done
      end
      expect(answer).to eq(:allow)
      # The reply came from the per-request channel, and nothing was consumed
      # from the job's queue to produce it.
      expect(main.event_queue.pending_kinds).to be_empty
    end
  end

  # The reply channel's handshake runs across three thread kinds (the worker,
  # the main thread, ACP threads) and is guarded by one mutex: the pop reads
  # the channel the request CREATED, a respond pushes under the same lock that
  # nils it, and a teardown answers and clears in ONE locked step.
  describe 'the reply channel handshake' do
    # The crash window: a teardown (an abort's #answer_owed_requests) nils the
    # channel between #request's creation and its pop. The pop must read the
    # channel the request created, or the round dies on a nil.pop instead of
    # stopping cleanly.
    it 'pops the channel it created even when the ivar is nilled under it' do
      task = new_task
      queue = Thread::Queue.new
      allow(Thread::Queue).to receive(:new).and_return(queue)
      # #request marks the job awaiting between the create and the pop: nil the
      # channel there, the way a concurrent teardown would.
      allow(task.job).to receive(:mark_awaiting).and_wrap_original do |orig, value, **rest|
        orig.call(value, **rest)
        task.instance_variable_set(:@pending_reply, nil) if value
      end
      round(task) do |w|
        w.push_event(type: :result, origin: :task, content: w.request(:dialog))
      end
      task.start

      wait_for { task.job.awaiting? }
      queue << 'the answer'

      answer = nil
      20.times do
        m = task.poll(0.5)
        next if m.nil?

        answer = m[:content] if m[:type] == :result
        break if m[:type] == :done
      end
      expect(answer).to eq('the answer')
    ensure
      task&.stop(0.5)
    end

    # The teardown's own half: answering a live channel and clearing it happen
    # under ONE lock, so a pop can never meet a channel nil-ed mid-answer.
    it 'answers a live channel and clears it in one locked step' do
      task = new_task
      queue = Thread::Queue.new
      task.instance_variable_set(:@pending_reply, queue)
      task.job.mark_awaiting(true, kind: :dialog)

      task.answer_owed_requests

      expect(queue.size).to eq(1)
      expect(task.instance_variable_get(:@pending_reply)).to be_nil
      expect(task.job.awaiting?).to be false
    end

    # A late answer (an answerer that raced the teardown) finds no channel and
    # routes to the job instead of pushing into an abandoned queue.
    it 'a response after the channel is gone is delivered to the job' do
      task = new_task
      queue = Thread::Queue.new
      task.instance_variable_set(:@pending_reply, queue)
      task.job.mark_awaiting(true, kind: :dialog)
      task.answer_owed_requests

      task.respond('late')

      # The late answer went to the job, not into the dead channel.
      expect(queue.size).to eq(1)
      expect(task.job.take_value(0)).to eq('late')
    end
  end

  # A submit typed while a request is outstanding waits in the job's queue. It
  # is claimed ONLY at the live turn's request boundary (TurnRunner asks the
  # session manager, which reads them off the owning job) - a finished round
  # never claims it: that is what smuggled a steering note into an unrelated
  # later prompt (issue #286).
  # An engine double whose session manager records the claims a turn makes, so
  # a spec can prove which round claimed which submit.
  def note_turn_engine
    Class.new do
      attr_reader :claims
      def initialize
        @claims  = []
        @logger  = Logger.new(File::NULL)
      end

      def session_manager
        Class.new do
          def run_prompt(_text) = nil
          def save_job_session = nil
        end.new
      end
      def logger = @logger
      def report_discarded_note(note)
        @claims << [:discarded, note]
      end
    end.new
  end

  # The submit is not swallowed by the reply: it waits in the job's queue for
  # the live turn's NEXT request, which is the only claim point.
  describe 'a submit held during a request stays held for the next request' do
    it 'stays in the queue when the request is answered' do
      turn_engine = note_turn_engine
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main     = registry.add_job(kind: :main)
      task = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
      task.prepare(turn_engine:)
      round(task) do
        Worker.current.push_event(type: :result, origin: :task, content: Worker.current.request(:dialog))
      end
      task.start

      msg = nil
      20.times { msg = task.poll(0.5); break if msg && msg[:type] == :__request__ }
      expect(msg[:type]).to eq(:__request__)

      # The submit waits in the job's queue while the request is open.
      main.submit('steer this turn')
      expect(main.event_queue.staged_size).to eq(0)
      expect(main.event_queue.inbox_empty?).to be false
      task.respond('allow')

      answer = nil
      20.times do
        m = task.poll(0.5)
        next if m.nil?

        answer = m[:content] if m[:type] == :result
        break if m[:type] == :done
      end
      expect(answer).to eq('allow')
      expect(main.event_queue.pending_kinds).to eq([:submit])
      expect(turn_engine.claims).to be_empty
    end
  end

  # A submit with NO live turn to fold it is not rejected and not parked in a
  # second container: the worker reads its OWN state, sees it is idle, and runs
  # the text as a turn.
  describe 'a submit on an idle worker runs a turn' do
    it 'runs it as a turn on the worker that already exists' do
      turn_engine = note_turn_engine
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      task = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
      task.prepare(turn_engine:)
      task.start
      thread = task.thread

      main.submit('steer nothing')
      # Wait on the STAGED window, not on the inbox: polling Thread::Queue#empty?
      # while the worker is parked in its timed pop keeps that pop from waking
      # (measured), so the note would never be admitted at all.
      20.times do
        break unless main.event_queue.staged_size.zero?

        sleep 0.05
      end
      expect(main.event_queue.pending_kinds).to be_empty
      expect(turn_engine.claims).to be_empty

      event = nil
      100.times do
        event = task.poll(0.1)
        break if event && event[:type] == :done
      end
      expect(event[:type]).to eq(:done)
      expect(task.alive?).to be true
      expect(task.thread).to equal(thread)
      task.stop
    end
  end

  # A :task round is the work the run loop posted for a job it started
  # (agent.explore): the block IS the task, and its return value is this
  # round's :done result - which is how a peer's findings reach the registry.
  describe 'a :task round (the work a started job was given)' do
    def task_round_worker
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job = registry.add_job(kind: :sub_agent)
      task = Worker.new(registry:, job:, logger: Logger.new(File::NULL))
      task.prepare(turn_engine: note_turn_engine)
      task.start
      task.submit_block(kind: :task, block: -> { 'findings from the peer' })
      [task, registry, job]
    end

    it 'runs the block as a turn and carries its value in the done event' do
      task, _registry, job = task_round_worker

      event = nil
      100.times do
        event = task.poll(0.1)
        break if event && event[:type] == :done
      end
      expect(event[:type]).to eq(:done)
      expect(event[:result]).to eq('findings from the peer')
      expect(event[:job]).to eq(job.id)
      task.stop
    end

    # The round announces its own wait, like every other named round kind.
    it 'announces the job it is running' do
      task, registry, _job = task_round_worker

      detail = nil
      100.times do
        event = registry.poll(0.1)
        break if event.nil? || event[:type] != :spinner_detail

        detail = event
      end
      expect(detail[:content]).to eq(message: 'Running a job')
      task.stop
    end
  end

  # The failure this closes (issue #286, owner field test): a peer answered
  # AFTER the asking turn had already made its last request. The delivery was
  # held, the worker idled, and the NEXT prompt threw the answer away as a
  # leftover note. A held delivery needs a round of its own.
  describe 'a peer delivery on an idle worker (the idle claim)' do
    def peer_turn_engine
      Class.new do
        attr_reader :peer_runs
        def initialize
          @peer_runs = 0
          @logger = Logger.new(File::NULL)
        end

        def logger = @logger
        def session_manager
          self
        end

        def run_peer_messages
          @peer_runs += 1
          Worker.current.job.take_peer_messages
        end

        # The real SessionManager has it; the worker's idle claim calls it.
        def take_peer_messages
          Worker.current.job.take_peer_messages
        end
      end.new
    end

    def idle_peer_job
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      task = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
      task.prepare(turn_engine: peer_turn_engine)
      task.start
      [task, registry, main]
    end

    it 'runs a round that claims the held delivery instead of leaving it queued' do
      task, registry, main = idle_peer_job
      main.deliver('4 * 8 = 32', from: 7)

      event = nil
      100.times do
        event = registry.poll(0.1)
        break if event && event[:type] == :done
      end

      expect(event[:type]).to eq(:done)
      # Claimed, not stranded: nothing is left for a later prompt to discard.
      expect(main.pending_peer_deliveries).to eq(0)
      expect(main.event_queue.pending_kinds).to be_empty
      # A relay round owes no result, so it must not close the job it ran on.
      expect(event[:round]).to eq(:relay)
      expect(task.alive?).to be true
      task.stop
    end

    # A delivery a turn already claimed must not start an empty round.
    it 'runs no round when nothing is held' do
      task, registry, _main = idle_peer_job

      expect(registry.poll(0.3)).to be_nil
      task.stop
    end
  end

  # The claim's owner is the round that made it (#823): run_round claims
  # :running at start and its ensure releases it BEFORE the round's :done is
  # published, so a reader that sees a round's end never sees a claim the
  # round no longer holds. The old shape was two REPAIRS (an idle-tick flip on
  # each side of the claim): a repair is a cross-thread check-then-act, and a
  # finish landing inside its window was clobbered back from :finished.
  describe 'the round owns and releases its :running claim (issue #823)' do
    def idle_status_job
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      task = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
      task.prepare(turn_engine: PROMPT_ENGINE)
      task.start
      [task, main]
    end

    # The stand-in the idle claim runs a relay round against (the same shape
    # the peer-delivery describe uses).
    def relay_turn_engine
      Class.new do
        def logger = Logger.new(File::NULL)
        def session_manager = self
        def run_peer_messages = Worker.current.job.take_peer_messages
      end.new
    end

    it 'releases the claim before the round\'s :done reaches a reader' do
      task, main = idle_status_job
      task.submit_block(kind: :compact, block: -> { nil })

      event = nil
      100.times do
        event = task.poll(0.1)
        break if event && event[:type] == :done
      end

      # The release precedes the :done push: by the time the event is readable
      # the claim is already gone.
      expect(event[:type]).to eq(:done)
      expect(main.status).to eq(:pending)
      task.stop
    end

    it 'holds the claim while the round is live, releases it at the end' do
      task, main = idle_status_job
      task.submit_block(kind: :compact, block: -> { sleep 0.4 })
      sleep 0.2

      expect(main.running?).to be true
      deadline = Time.now + 5
      sleep 0.05 while main.running? && Time.now < deadline
      expect(main.status).to eq(:pending)
      task.stop
    end

    it 'never re-opens a finished job while the worker idles' do
      task, main = idle_status_job
      main.finish

      sleep 0.5

      expect(main.status).to eq(:finished)
      task.stop
    end

    # The resumed-closed shape (issue #286, the e63caae8 pile-up): a resume
    # restores a saved :finished job and its worker. The relay round re-opens
    # it (mark_running) and its ensure releases the claim again, and the round's
    # :done must NOT close it as finished - a round's :done ends the TURN,
    # only a #finish closes the job.
    it 're-opens a resumed finished job and keeps it open across a relay round' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      stale = registry.add_job(kind: :sub_agent, requested_by: main)
      task = Worker.new(registry:, job: stale, logger: Logger.new(File::NULL))
      task.prepare(turn_engine: relay_turn_engine)
      task.start
      stale.restore_status('finished')
      stale.deliver('late answer', from: main.id)

      deadline = Time.now + 5
      loop do
        event = registry.poll(0.1)
        break if event && event[:type] == :done && event[:job] == stale.id
        raise 'no relay round :done' if Time.now > deadline
      end
      sleep 0.3

      # Re-opened by the round that ran on it, not closed by its :done:
      # the job stays a live conversant its worker can drive again.
      expect(stale.finished?).to be false
      expect(stale.status).to eq(:pending)
      task.stop
    end

    # A claim no round ever ran (posted to a reader that died before admitting
    # it) dies with the worker: #stop releases it once the thread is gone.
    it 'a stopped worker releases a claim no round ran' do
      task, main = idle_status_job
      main.mark_running

      task.stop

      expect(main.status).to eq(:pending)
    end

    # A round killed mid-flight never runs its ensure, so the claim it made
    # goes with the thread: #stop releases it once the thread is gone.
    it 'releases the claim of a round killed mid-flight' do
      task, main = idle_status_job
      task.submit_block(kind: :compact, block: -> {
        loop do
          begin
            sleep 0.05
          rescue Interrupt
            sleep 0.05
          end
        end
      })
      expect(wait_for { main.running? }).to be true

      task.stop(0)

      expect(main.status).to eq(:pending)
    end
  end

  describe 'stop' do
    it 'joins the thread and sets @thread to nil' do
      task = new_task
      round(task) do |t|
        t.request(:forever) # blocks forever
      end
      task.start
      expect(task.alive?).to be(true)

      task.stop(2)
      expect(task.thread).to be_nil
    end

    # Ctrl+C: the default join grace is short, not 5s. A task thread blocked in
    # a long call (the LLM read) never reads STOP, so the old 5s join was why an
    # interrupted turn stalled ~5s before killing it.
    it 'uses a short default join grace (Ctrl+C must not stall on a blocked thread)' do
      expect(described_class::DEFAULT_STOP_JOIN_TIMEOUT).to be <= 1.0
    end

    # A force-stopped turn answers every request it still owes with a VALUE,
    # not a stop signal: a requester blocked on that request would raise on a
    # signal. Here the owed request belongs to another job (a background
    # round), so it is answered and the stopping worker still gets its own
    # :shutdown on its EventQueue.
    it 'answers another job owed request and posts :shutdown on its own queue' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      background = registry.add_job(kind: :command, requested_by: main)
      task = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
      background.mark_awaiting

      task.stop(0.1)

      expect(background.take_value(0)).to eq(Job::INTERRUPTED_ANSWER)
      kinds = []
      kinds << task.event_queue.admit_next(timeout: 0).kind until task.event_queue.inbox_empty?
      expect(kinds).to eq([:shutdown])
    end

    # When the owed request is the stopping job's OWN inbox, the interrupted
    # answer already lands there once (no second delivery on top of it). The
    # stopping worker's own queue is not drained by anyone after the stop, so
    # the answer is read from the job's queue by its reader (Job#take_value).
    it 'delivers the interrupted answer to its own inbox once' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      task = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
      main.mark_awaiting

      task.stop(0.1)

      answer = main.take_value(0.5)
      expect(answer).to eq(Job::INTERRUPTED_ANSWER)
      expect(main.awaiting?).to be false
      expect(main.event_queue.inbox_empty?).to be true
      expect(main.take_value(0)).to be_nil
    end

    # The shape the run's exit takes when a dialog is pending: the round
    # is blocked in #request, the stop answers it, and the loop still owes one
    # step - admit, claim, dispatch - before the :shutdown ends the thread. A
    # kill in that gap left the event unread 8/8 measured; the grace now covers
    # the loop's read and not only the round's end.
    it 'lets the loop read the :shutdown of a round blocked in a request' do
      task = new_task
      round(task) { |w| w.request(:dialog) }
      task.start
      wait_for { task.job.awaiting? }
      task.stop(2)

      expect(task.alive?).to be(false)
      expect(task.event_queue.pending_kinds).to eq([])
      expect(task.event_queue.inbox_empty?).to be(true)
    end

    it 'still kills a thread the grace ran out on' do
      task = new_task
      round(task) { |w| w.request(:dialog) }
      task.start
      wait_for { task.job.awaiting? }
      task.stop(0)

      expect(task.alive?).to be(false)
      expect(task.thread).to be_nil
    end

    # The window goes with the thread that owned it: a force-stopped worker can
    # never stage again, so the job's OWN reader - the main-thread poll over a
    # finished peer's answer (Job#take_value) - claims it instead of raising at
    # a thread that is gone.
    it 'hands the staged window back to the job reader that outlives it' do
      task = new_task
      round(task) { |w| w.request(:dialog) }
      task.start
      wait_for { task.job.awaiting? }
      task.stop(2)

      task.job.deliver('a late answer', from: 7)
      expect(task.job.take_value(0.5)).to eq('a late answer')
    end

    # The kill leaves the signals stop posted to end the thread unread in the
    # inbox, and a rebuilt worker would admit the stale :shutdown and end
    # before any round runs - the job with no reader again, the exact shape the
    # force-stop exists to end. The gone worker's control signals are purged,
    # so the replacement starts clean and the next round runs on it.
    it 'purges a killed worker\'s control signals so a rebuilt worker reads' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      task = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
      task.start
      # A round that ignores the abort's StopSignal: it rescues and keeps
      # going, the way a round blocked in a C call never observes the raise.
      task.submit_block(kind: :compact, block: -> {
        loop do
          begin
            sleep 0.05
          rescue Interrupt
            sleep 0.05
          end
        end
      })
      expect(wait_for { main.running? }).to be true

      task.abort(0.1)
      expect(task.turn_live?).to be true # the round ignored the abort
      main.stop_worker

      expect(task.alive?).to be(false)
      expect(main.event_queue.inbox_empty?).to be(true)

      replacement = registry.worker_for(main)
      expect(replacement.alive?).to be(true)
      ran = Queue.new
      replacement.submit_block(kind: :compact, block: -> { ran << :ran })
      expect(wait_for { !ran.empty? }).to be true
      expect(replacement.alive?).to be(true)
    ensure
      replacement&.stop(0.1)
    end
  end

  # issue #286 step 4: a mid-run Ctrl+C aborts the TURN, not the worker. The
  # worker thread runs for the job's whole life, so an abort unwinds a live
  # round and the loop keeps polling - nothing parks, nothing is revived.
  describe 'abort' do
    # A worker is not in its round the instant #start returns. Wait for the
    # round to be live before unwinding it.
    def wait_for_turn(task)
      200.times do
        break if task.job.running?
        sleep 0.01
      end
    end

    def drain_types(task)
      drain_all(task).map { |e| e[:type] }
    end

    # The events themselves, for the rare spec that reads an event content (the
    # label of an :error_ctrl is the point of a #716 spec).
    def drain_all(task)
      events = []
      100.times do
        m = task.poll(0.1)
        if m
          events << m
        elsif !events.empty?
          break
        end
      end
      events
    end

    # A turn that opens a dialog and waits for its answer, the way a tool call
    # or a ui.dialog does: the block is inside the round, on the worker thread.
    def dialog_turn_engine
      manager = Class.new do
        def run_prompt(*)
          Worker.current.request(:confirm, question: 'Proceed?')
          :ok
        end
        # A request writes the job's session before it blocks (#792).
        def save_job_session = nil
      end.new
      turn_engine = Object.new
      turn_engine.define_singleton_method(:session_manager) { manager }
      turn_engine
    end

    it 'posts :stop, not :shutdown, on its own queue' do
      task = round(new_task) { }
      task.start
      task.abort(0.1)

      # A :shutdown would have ENDED the loop; the worker is still running.
      expect(task.alive?).to be true
      expect(task.event_queue.pending_kinds).not_to include(:shutdown)
    end

    it 'unwinds the live turn and pushes :error_ctrl + :done' do
      task = round(new_task) { sleep 5 }
      task.start
      wait_for_turn(task)
      task.abort(2)

      expect(drain_types(task)).to eq(%i[spinner_detail error_ctrl done])
      expect(task.alive?).to be true
    end

    # An IDLE worker has no live round to unwind: an abort is a no-op that
    # leaves the worker polling. The :stop it takes from its own pop discards
    # the work staged before it and the loop continues.
    it 'is safe on an idle worker (nothing to unwind)' do
      task = round(new_task) { }
      task.start
      drain_types(task) # the first round's :done
      task.abort(0.1)
      task.abort(0.1)

      expect(task.alive?).to be true
      expect(task.event_queue.pending_kinds).to be_empty
    end

    # The abort leaves the SAME worker running: the next submit runs on the
    # thread that was aborted, with no new thread and no revive. The drain
    # starts after the aborted round's own :error_ctrl + :done have been read,
    # which is what MainLoop does between turns.
    it 'leaves the same worker running the next turn' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      task = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
      task.start
      round(task) { sleep 5 }
      thread = task.thread
      wait_for_turn(task)
      task.abort(2)
      expect(task.alive?).to be true
      expect(task.thread).to equal(thread)
      expect(main.worker).to equal(task)
      expect(drain_types(task)).to eq(%i[spinner_detail error_ctrl done])

      round(task) { :second }
      # The drain above never records, and the aborted round's own ensure has
      # released its claim: this worker is idle, so the second round simply
      # runs. The shape under test is that the SAME worker runs it.
      expect(drain_types(task)).to eq(%i[spinner_detail done])
    end

    # An aborted turn answers what it owes, exactly like #stop does.
    it 'answers a request the aborted turn still owes' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      background = registry.add_job(kind: :command, requested_by: main)
      task = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
      background.mark_awaiting

      task.abort(0.1)

      expect(background.take_value(0)).to eq(Job::INTERRUPTED_ANSWER)
    end

    # The reported shape (#716): Ctrl+C while the turn waits on a dialog. The
    # :stop reaches the round's NEXT safe point (inside #request, where the
    # sweep cannot run a signal) and the submit typed before the abort is staged
    # beside it. The turn aborts, and the loop's own claim applies the :stop rule
    # - the cancelled work never becomes a turn of its own.
    it 'a :stop staged at the request safe point is applied by the loop' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main     = registry.add_job(kind: :main)
      task     = Worker.new(registry:, job: main, logger: Logger.new(File::NULL))
                           .prepare(turn_engine: dialog_turn_engine)
      task.submit_prompt('a turn that opens a dialog')
      task.start
      wait_for { main.awaiting? }
      task.submit_prompt('work typed before Ctrl+C')
      task.abort(2)

      # ONE request: the sweep no longer crashes on the signal, and the
      # cancelled submit never opened a dialog of its own.
      events = drain_all(task)
      expect(events.map { |e| e[:type] })
        .to eq(%i[spinner_detail __request__ error_ctrl done])
      stopped = events.find { |e| e[:type] == :error_ctrl }
      expect(stopped[:content]).to match(/the turn was stopped/)
      expect(wait_for { main.event_queue.staged_empty? }).to be true
      expect(task.alive?).to be true
    ensure
      task&.stop(0.5)
    end

    # The abort's Thread#raise can land AFTER its own round had ended: answering
    # what a turn owes is what ENDS a turn blocked in a request, so the raise is
    # a step behind the exit. A signal that missed the round must not end the
    # thread - a job whose worker died has no reader for its queue (#716).
    it 'keeps polling when a StopSignal lands between rounds' do
      task = round(new_task) { nil }
      task.start
      drain_types(task) # the round's :done: the thread is back in its own loop
      task.signal_thread(described_class::StopSignal)

      # The loop wakes on its 0.1s cadence, so by now the raise has landed and
      # the ONLY thing that can have ended the thread is the signal itself.
      sleep 0.3
      expect(task.alive?).to be true

      round(task) { :second }
      expect(drain_types(task)).to eq(%i[spinner_detail done])
    ensure
      task&.stop(0.5)
    end
  end

  describe 'Worker.puts (single event queue)' do
    it 'pushes :text events onto the active task outbox' do
      task = new_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task

      begin
        Worker.puts 'hello from task'
        Worker.puts 'second line'
      ensure
        Thread.current[:harness_worker] = old_current
      end

      events = drain_outbox(task)
      expect(events.map { |m| m[:type] }).to eq(%i[text text])
      expect(events[0][:content]).to eq('hello from task')
      expect(events[1][:content]).to eq('second line')
    end

    it 'is a no-op when no task is active (CLI owns main-thread output)' do
      expect { Worker.puts 'no task around' }.not_to raise_error
    end
  end

  # Tool.puts is gone (issue #146): a status emitter states a VERDICT and the
  # bracket label, and UI::Renderer builds the line from them.
  describe 'Tool#status (tools push a verdict event onto the active task outbox)' do
    it 'pushes the verdict type with the tool name as origin' do
      task = new_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      tool = Class.new(Tool) do
        def initialize(logger: Logger.new(File::NULL))
          super(name: 'test.tool', description: 'spec tool', parameters: {}, logger:)
        end
      end.new

      begin
        tool.status(:ok, 'ok')
      ensure
        Thread.current[:harness_worker] = old_current
      end

      events = drain_outbox(task)
      expect(events[0][:type]).to eq(:status_ok)
      expect(events[0][:origin]).to eq('test.tool')
      expect(events[0][:content]).to eq('ok')
      expect(UI::Renderer.new.line(**events[0].slice(:type, :content, :origin))).to eq(
        '  [test.tool] ✓ ok'
      )
    end

    it 'is a no-op when no task is active (CLI owns main-thread output)' do
      expect { Tool.push_status(label: 'test.tool', verdict: :ok, message: 'ok') }.not_to raise_error
    end
  end

  describe 'Worker.emit (structured events on the outbox)' do
    it 'pushes a typed event onto the active task outbox' do
      task = new_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task

      begin
        Worker.emit(:plan, origin: :turn_engine, content: 'read the tool first')
      ensure
        Thread.current[:harness_worker] = old_current
      end

      events = drain_outbox(task)
      expect(events[0][:type]).to eq(:plan)
      expect(events[0][:origin]).to eq(:turn_engine)
      expect(events[0][:content]).to eq('read the tool first')
    end

    it 'is a no-op when no task is active (nothing to drain for)' do
      expect { Worker.emit(:stats, origin: :turn_engine, content: '3 iterations') }.not_to raise_error
    end

    it 'stores non-string payloads (e.g. spinner_detail Hashes) intact' do
      task = new_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task

      begin
        payload = { message: 'Sending', suffix: 'ctx 99%' }
        Worker.emit(:spinner_detail, origin: :session_manager, content: payload)
      ensure
        Thread.current[:harness_worker] = old_current
      end

      events = drain_outbox(task)
      expect(events[0][:type]).to eq(:spinner_detail)
      expect(events[0][:content]).to be_a(Hash)
      expect(events[0][:content][:message]).to eq('Sending')
    end
  end

  # issue #221 review (bug 1): the spinner content the task asked for is
  # remembered, so a spinner rebuilt later in the same wait does not fall
  # back to the bare 'Working' default.
  # issue #286: the head cell IS the memory. A re-point lands in the buffer's
  # head (never the tail), and the rebuild reads the most recently updated
  # spinner head cell - so the live state and the replay are the same object.
  describe 'spinner head memory (issue #286)' do
    let(:task) { new_task }

    it 'the spinner head cell is nil until a re-point lands in the head' do
      expect(task.job.buffer.latest_head(:spinner_detail)).to be_nil
    end

    it 'a re-point lands as a head cell, never a tail entry' do
      task.job.buffer.put(type: :spinner_detail, origin: :session_manager,
                      content: { message: 'Sending', suffix: 'ctx 12%' })

      expect(task.job.buffer.head.size).to eq(1)
      expect(task.job.buffer.tail).to be_empty
      expect(task.job.buffer.latest_head(:spinner_detail).content)
        .to eq(message: 'Sending', suffix: 'ctx 12%')
    end

    # A new wait must re-play its OWN re-point, not one from a finished wait:
    # the head cell for a spinner is replaced, so it holds the newest state.
    it 'the head holds the newest re-point, not one from an earlier wait' do
      task.job.buffer.put(type: :spinner_detail, origin: :session_manager,
                      content: { message: 'Compacting session mid-task' })
      task.job.buffer.put(type: :spinner_detail, origin: :session_manager,
                      content: { message: 'Sending to model' })

      expect(task.job.buffer.latest_head(:spinner_detail).content).to eq(message: 'Sending to model')
    end

  end

  describe 'Worker#elapsed_label (issue #277)' do
    it 'counts whole seconds below a minute' do
      task = new_task
      task.instance_variable_set(:@started_at, Time.now - 12.7)

      expect(task.elapsed_label).to eq('12s')
    end

    it 'switches to minutes past a minute, zero-padded seconds' do
      task = new_task
      task.instance_variable_set(:@started_at, Time.now - 123)

      expect(task.elapsed_label).to eq('2m 03s')
    end
  end


  # issue #286 increment 2: a worker built for a job reads the registry's ONE
  # queue instead of its own outbox, and the block's value becomes the result
  # the caller awaits on :done.
  describe 'a worker built for a job (the registry is the executor)' do
    def registry_task(registry, job, logger: Logger.new(File::NULL))
      task = Worker.new(registry:, job:, logger:)
      task
    end

    it 'a response with no live request is delivered to its job' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job = registry.add_job(kind: :main)
      task = registry_task(registry, job)
      task.respond('answer')

      # Same queue seen from both sides - the registry routes answers to it.
      expect(job.take_value(0)).to eq('answer')
    end

    # A Worker is a job's RUNNER, not the queue's reader: #poll hands back the next
    # event whatever job it names. Deciding which job's events to show - and
    # recording the rest - is the drain loop's (main_loop_spec).
    it 'poll returns a foreign-job event without recording it' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)
      other = registry.add_job(kind: :command, requested_by: main)
      task = registry_task(registry, main)
      other.push_event(type: :text, origin: :task, content: 'from job 1')

      event = task.poll(0)
      expect(event[:job]).to eq(other.id)
      expect(other.buffer.tail).to be_empty
      expect(main.buffer.tail).to be_empty
    end

    # A :save ask is a queue event, not a flag: the worker that owns the job
    # writes the job's own session on its own thread when the event is taken.
    describe 'a :save event on the job queue (issue #548 F)' do
      def save_job(registry)
        job = registry.add_job(kind: :main)
        job.attach_turn_engine(bare_turn_engine)
        job.request_save
        job
      end

      def recording_manager
        manager = Object.new
        hits  = 0
        manager.define_singleton_method(:save_job_session) { hits += 1 }
        manager.define_singleton_method(:hits) { hits }
        manager
      end

      it 'the worker writes the job own session when it takes the event' do
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        job      = save_job(registry)
        manager  = recording_manager
        turn_engine = Object.new
        turn_engine.define_singleton_method(:session_manager) { manager }
        turn_engine.define_singleton_method(:logger) { Logger.new(File::NULL) }
        task = Worker.new(registry:, job:, logger: Logger.new(File::NULL)).prepare(turn_engine: turn_engine)

        task.dispatch(job.event_queue.admit_next(timeout: 0))

        expect(manager.hits).to eq(1)
      end

      it 'a job with no turn_engine saves nothing and raises nothing' do
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        job      = save_job(registry)
        task     = Worker.new(registry:, job:, logger: Logger.new(File::NULL))

        expect { task.dispatch(job.event_queue.admit_next(timeout: 0)) }.not_to raise_error
        expect(drain_outbox(task).map { |e| e[:type] }).to eq([])
      end

      # One sweep writes the chain ONCE whatever its asks carry (issue #673). The
      # asks the run posts are byte-identical and already collapse in
      # EventQueue#dispatch - an Event is a VALUE struct, so Array#delete drops
      # every equal one (measured: analysis/673/measure.rb) - so these asks are
      # deliberately NOT equal: the rule must not rest on that accident.
      it 'a sweep of several asks performs one write, whatever the asks carry' do
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        job      = registry.add_job(kind: :main)
        job.attach_turn_engine(bare_turn_engine)
        3.times do |i|
          job.event_queue.post(
            QueuedEvent.build(kind: :save, job_id: job.id, correlation: "beat#{i}"))
        end
        manager = recording_manager
        turn_engine = Object.new
        turn_engine.define_singleton_method(:session_manager) { manager }
        task = Worker.new(registry:, job:, logger: Logger.new(File::NULL)).prepare(turn_engine:)

        task.service_block_events

        expect(manager.hits).to eq(1)
        expect(job.event_queue.staged_size).to eq(0)
      end

      # The collapse must not reorder what a write captures: the one write comes
      # AFTER the sweep's block events, so a :compact served beside the asks is
      # in the chain that lands on disk.
      it 'the single write lands after the block events of the same sweep' do
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        job      = save_job(registry)
        order    = []
        manager  = Object.new
        manager.define_singleton_method(:save_job_session) { order << :save }
        turn_engine  = Object.new
        turn_engine.define_singleton_method(:session_manager) { manager }
        job.request_save
        job.event_queue.post(QueuedEvent.build(kind: :compact, job_id: job.id,
                                               block: -> { order << :compact }))
        task = Worker.new(registry:, job:, logger: Logger.new(File::NULL)).prepare(turn_engine:)

        task.service_block_events

        expect(order).to eq([:compact, :save])
      end
    end

    # issue #766: the info line belongs to a save that actually WROTE. The
    # heartbeat asks every interval, and a job whose files are already on disk
    # writes nothing: the skip is a debug line, the console stays quiet.
    describe 'the save log follows the write (issue #766)' do
      def dispatch_one_save(log_io, returned)
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        job      = registry.add_job(kind: :main)
        job.attach_turn_engine(bare_turn_engine)
        job.request_save
        manager = Object.new
        manager.define_singleton_method(:save_job_session) { returned }
        turn_engine = Object.new
        turn_engine.define_singleton_method(:session_manager) { manager }
        turn_engine.define_singleton_method(:logger) { Logger.new(File::NULL) }
        task = Worker.new(registry:, job:,
                          logger: Logger.new(log_io)).prepare(turn_engine: turn_engine)

        task.dispatch(job.event_queue.admit_next(timeout: 0))
      end

      it 'a save that wrote logs the info line' do
        log_io = StringIO.new

        dispatch_one_save(log_io, true)

        expect(log_io.string).to include('job 0 saved on request')
      end

      it 'a save that changed nothing logs no info line, a debug skip instead' do
        log_io = StringIO.new

        dispatch_one_save(log_io, false)

        expect(log_io.string).not_to include('saved on request')
        expect(log_io.string).to include('save skipped: nothing changed on disk')
      end
    end

    # A control signal carries no block, so the round's safe point must leave it
    # in the window: only #dispatch may consume one, because it applies the
    # discard rule the signal carries (issue #716).
    describe 'a control signal at the safe point (issue #716)' do
      def signal_job(registry)
        job = registry.add_job(kind: :main)
        job.attach_turn_engine(bare_turn_engine)
        job
      end

      def quiet_turn_engine(order = [])
        manager = Object.new
        manager.define_singleton_method(:save_job_session) { order << :save }
        turn_engine = Object.new
        turn_engine.define_singleton_method(:session_manager) { manager }
        turn_engine
      end

      def sweep_task(registry, job, turn_engine)
        Worker.new(registry:, job:, logger: Logger.new(File::NULL)).prepare(turn_engine:)
      end

      %i[stop shutdown].each do |kind|
        it "the sweep never calls a staged :#{kind}" do
          registry = JobRegistry.new(logger: Logger.new(File::NULL))
          job      = signal_job(registry)
          job.event_queue.post(QueuedEvent.build(kind: kind, job_id: job.id))
          task     = sweep_task(registry, job, quiet_turn_engine)

          task.service_block_events

          # The old shape called nil.call: the crash surfaced as an error_ctrl,
          # and the signal was consumed by a claim that could not apply its rule.
          expect(drain_outbox(task).map { |e| e[:type] }).to eq([])
          expect(job.event_queue.pending_kinds).to eq([kind])
        end
      end

      it 'the signal does not stop the sweep from serving what was queued after it' do
        # Events staged AFTER a :stop survive the discard rule, so this round
        # still gets its compact and its one write.
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        job      = signal_job(registry)
        order    = []
        job.event_queue.post(QueuedEvent.build(kind: :stop, job_id: job.id))
        job.event_queue.post(QueuedEvent.build(kind: :compact, job_id: job.id,
                                               block: -> { order << :compact }))
        job.request_save
        task = sweep_task(registry, job, quiet_turn_engine(order))

        task.service_block_events

        expect(order).to eq(%i[compact save])
        expect(job.event_queue.pending_kinds).to eq([:stop])
      end

      it 'dispatching a signal found mid-window discards the work staged before it' do
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        job      = signal_job(registry)
        job.event_queue.post(
          QueuedEvent.build(kind: :submit, job_id: job.id, payload: 'doomed'))
        job.event_queue.post(QueuedEvent.build(kind: :stop, job_id: job.id))
        job.event_queue.admit_arrived
        task = Worker.new(registry:, job:, logger: Logger.new(File::NULL))

        expect(task.dispatch(job.event_queue.peek_staged_signal)).to eq(:park)
        expect(job.event_queue.staged_size).to eq(0)
      end

      # The claim of the staged window is the only way to reach a signal the
      # sweep left there: the pop only ever sees the inbox.
      it 'the idle loop claims a signal the sweep left staged behind a submit' do
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        job      = signal_job(registry)
        task = Worker.new(registry:, job:, logger: Logger.new(File::NULL))
                     .prepare(turn_engine: quiet_turn_engine)
        # A round that queues a submit and then a :stop: the round's own sweep
        # admits both into the window and leaves the signal there.
        task.submit_block(kind: :compact, block: lambda {
          job.event_queue.post(
            QueuedEvent.build(kind: :submit, job_id: job.id, payload: 'doomed'))
          job.event_queue.post(QueuedEvent.build(kind: :stop, job_id: job.id))
        })
        task.start

        # The window is cleared only once the loop has dispatched the signal.
        settled = -> { job.event_queue.staged_empty? && job.event_queue.inbox_empty? }
        expect(wait_for(&settled)).to be true
        # The submit died with the stop: only the compact round announced.
        expect(drain_outbox(task).map { |e| e[:type] }).to eq(%i[spinner_detail done])
      ensure
        task&.stop(0.5)
      end
    end

    # #run_round pushes :done with the block's value; JobRegistry#record turns
    # that event into the job's finish + result - for a NON-foreground job. The
    # foreground job is never finished by its own turn :done (see below), which
    # is what kept the run's main job off the /jobs roster once its turn ended.
    it 'the block value lands as the :done result record finishes the job with' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      registry.add_job(kind: :main) # the foreground job, kept out of the way
      job = registry.add_job(kind: :sub_agent, requested_by: registry.jobs.first)

      registry.record(job.push_event(type: :done, result: :turn_value))

      expect(job.finished?).to be true
      expect(job.result).to eq(:turn_value)
    end

    # A foreground job's own round :done ends its TURN, not the job: it stays
    # open so the live roster (and the next prompt) still has it. (issue #633)
    it 'a foreground job is not finished by its own turn :done' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      main = registry.add_job(kind: :main)

      registry.record(main.push_event(type: :done, result: :turn_value))

      expect(main.finished?).to be false
    end

    # A worker failure is REPORTED, never fatal to the loop: the worker's own
    # logger is a real Logger, so the report cannot be what kills the thread
    # (the round's own rescue already owns the console line).
    it 'a round failure keeps the worker alive' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job = registry.add_job(kind: :main)
      task = registry_task(registry, job)
      task.start
      task.submit_block(kind: :compact, block: -> { raise "the round broke" })
      until task.poll(0.1)
      end
      expect(task.alive?).to be true
      task.stop
    end

    it 'record_worker_error writes the detailed trace to the worker logger' do
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job = registry.add_job(kind: :main)
      log_io = StringIO.new
      task = registry_task(registry, job, logger: Logger.new(log_io))

      task.record_worker_error(RuntimeError.new("boom"), "round failed")

      expect(log_io.string).to include("round failed: RuntimeError: boom")
    end
  end
end
