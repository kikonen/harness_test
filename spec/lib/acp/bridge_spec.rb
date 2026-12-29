# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"
require "acp/bridge"
require "session_locator"
require "system_settings"
require "logger"
require "ui/dialog"

RSpec.describe Acp::Bridge do
  let(:logger) { Logger.new(File::NULL) }
  let(:worker) { double("worker", abort: nil, respond: nil, turn_live?: false) }
  let(:session_manager) { double("session_manager", switch_profile: nil) }
  let(:model_config) { double("model_config", active_profile_id: nil) }
  let(:turn_engine) { double("turn engine", session_manager:, model_config:) }
  let(:job) do
    instance_double(
      Job, id: 7, worker:, awaiting?: true, turn_engine:
    )
  end
  # The real settings view the factory exposes: the bridge reads the profile
  # catalogue, the resolved default and the id lookup through it.
  let(:settings) do
    SystemSettings.from_options(
      model_profiles: [
        { id: "fast", model: "fast-model", url: "http://fast.test/v1" },
        { id: "strong", model: "strong-model", url: "http://strong.test/v1" }
      ],
      default_profile_id: "fast")
  end
  # The run's own state dir: the bridge's session map is written beside it, so
  # the load examples round-trip real files instead of a stub.
  let(:workdir) { Dir.mktmpdir("acp-bridge") }
  let(:locator) { SessionLocator.new(workdir, session_id: "run1") }
  let(:factory) do
    d = double("factory")
    allow(d).to receive(:settings).and_return(settings)
    allow(d).to receive(:locator).and_return(locator)
    d
  end
  let(:file_list) { double("file_list", workdir: "/work") }
  let(:events) { Queue.new }
  let(:registry) do
    d = double("registry")
    allow(d).to receive(:record_user_prompt)
    allow(d).to receive(:route_input)
    allow(d).to receive(:job) { |id| { 7 => job }[id] }
    allow(d).to receive(:tick) do
      events.pop(true)
    rescue ThreadError
      sleep 0.01
      nil
    end
    d
  end
  subject(:bridge) do
    described_class.new(registry:, turn_engine_factory: factory, file_list:, logger:)
  end

  before do
    allow(factory).to receive(:add_turn_engine_job)
      .with(kind: :main, launch: :spawn, base_file_list: file_list, resume_data: nil)
      .and_return(job)
  end

  after do
    FileUtils.remove_entry(workdir)
  end

  def prompt_text
    blocks = [{ "type" => "text", "text" => "hello" }]
    bridge.prompt(session_id: "s1", cwd: "/work", blocks:) { |_update| nil }
  end

  def done_event
    { job: 7, type: :done, result: "hi there", round: :submit }
  end

  # A cancel over a live turn is HELD for the bridge's window before it aborts,
  # so an example that needs the abort to have landed builds its own bridge with
  # a window short enough to outlast, then waits it out.
  def held_cancel_bridge(window = 0.01)
    described_class.new(
      registry:, turn_engine_factory: factory, file_list:, logger:,
      cancel_window: window)
  end

  # The front end declares what a dialog may carry: ACP carries neither a typed
  # answer nor several picks, so producers build the shape it can show.
  it "declares the dialog shapes this front end can show" do
    bridge
    expect(UI::Dialog.capability.free_text).to be(false)
    expect(UI::Dialog.capability.multi_select).to be(false)
  end

  it "records the prompt on its job and routes it, then answers end_turn" do
    expect(registry).to receive(:record_user_prompt)
      .with("hello", job:)
    expect(registry).to receive(:route_input).with(7, "hello")
    events << done_event

    updates = []
    result = bridge.prompt(
      session_id: "s1", cwd: "/work",
      blocks: [{ "type" => "text", "text" => "hello" }]) do |u|
      updates << u
    end

    expect(result).to eq("end_turn")
    expect(updates).to eq([{
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text: "hi there" }
    }])
  end

  it "answers the pending prompt cancelled at once, and leaves the worker alone" do
    # The client waits for THIS answer before it sends the note (#764): an
    # answer held until the turn ends keeps that note from ever arriving.
    updates = []
    result = nil
    turn = Thread.new do
      result = bridge.prompt(
        session_id: "s1", cwd: "/work",
        blocks: [{ "type" => "text", "text" => "hello" }]) { |u| updates << u }
    end
    sleep 0.05
    bridge.cancel("s1")
    turn.join(2)

    expect(result).to eq("cancelled")
    expect(worker).not_to have_received(:abort)
    events << done_event
    sleep 0.2 # the drain a cancel started ends on that :done
    # The round runs on after its prompt was answered, and what it says next
    # is the client's to see.
    expect(updates.map { |u| u[:sessionUpdate] }).to eq(["agent_message_chunk"])
  end

  it "keeps serving a settled round's request after its prompt was answered" do
    # The worker runs on and can still raise one, and a request nobody answers
    # blocks it for the rest of the run.
    expect(worker).to receive(:respond).with(UI::Dialog::CLIENT_FAILURE)
    turn = Thread.new do
      bridge.prompt(
        session_id: "s1", cwd: "/work",
        blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }
    end
    sleep 0.05
    bridge.cancel("s1")
    events << { job: 7, type: :__request__, kind: :dialog }
    events << done_event
    sleep 0.2
    turn.join
  end

  it "cancels through the job's worker without waiting for the turn lock" do
    # A cancel that took the turn lock would deadlock here: the prompt thread
    # holds it and waits for the done event this thread pushes AFTER cancel.
    expect(worker).to receive(:abort)
    bridge = held_cancel_bridge

    turn = Thread.new do
      bridge.prompt(session_id: "s1", cwd: "/work",
                    blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }
    end
    sleep 0.05
    bridge.cancel("s1")
    sleep 0.05 # the held window expired, so the abort reached the worker
    events << done_event
    sleep 0.1
    turn.join
  end

  # #797: a round that ignored the abort is force-stopped and its worker
  # rebuilt, so the next prompt runs as a fresh turn instead of parking into
  # the cancelled one (Worker#dispatch). MainLoop#abort_turn does the same for
  # the console (#604).
  it "force-stops a round that ignored the abort, on the no-hold path" do
    stubborn = double("worker", abort: nil, turn_live?: true)
    allow(job).to receive(:worker).and_return(stubborn)
    allow(job).to receive(:stop_worker)
    allow(registry).to receive(:worker_for)

    events << done_event
    bridge.prompt(session_id: "s1", cwd: "/work",
                  blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }
    bridge.cancel("s1") # the turn already ended: the cancel takes the no-hold path

    expect(stubborn).to have_received(:abort)
    expect(job).to have_received(:stop_worker)
    expect(registry).to have_received(:worker_for).with(job)
  end

  it "force-stops the held round's worker when the window expires mid-round" do
    stubborn = double("worker", abort: nil, turn_live?: true)
    allow(job).to receive(:worker).and_return(stubborn)
    allow(job).to receive(:stop_worker)
    allow(registry).to receive(:worker_for)

    bridge = held_cancel_bridge(0.01)
    turn = Thread.new do
      bridge.prompt(session_id: "s1", cwd: "/work",
                    blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }
    end
    sleep 0.05
    bridge.cancel("s1") # settles the turn and opens the cancel window
    sleep 0.2           # the window expired: the abort landed, the round did not
    events << done_event
    sleep 0.1
    turn.join

    expect(stubborn).to have_received(:abort)
    expect(job).to have_received(:stop_worker)
    expect(registry).to have_received(:worker_for).with(job)
  end

  it "takes a cancel on a job whose worker is already gone without rebuilding" do
    allow(job).to receive(:worker).and_return(nil)
    allow(job).to receive(:stop_worker)
    allow(registry).to receive(:worker_for)

    events << done_event
    bridge.prompt(session_id: "s1", cwd: "/work",
                  blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }
    bridge.cancel("s1") # the no-hold path: abort_round finds no worker

    expect(job).not_to have_received(:stop_worker)
    expect(registry).not_to have_received(:worker_for)
  end

  it "declines a request that would otherwise block the worker" do
    expect(worker).to receive(:respond).with(UI::Dialog::CLIENT_FAILURE)
    events << { job: 7, type: :__request__, kind: :dialog }
    events << done_event

    bridge.prompt(
      session_id: "s1", cwd: "/work",
      blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }
  end

  it "ignores events belonging to another job" do
    events << { job: 99, type: :done, result: "not mine", round: :submit }
    events << done_event

    result = bridge.prompt(
      session_id: "s1", cwd: "/work",
      blocks: [{ "type" => "text", "text" => "hello" }]) { |_update| nil }

    expect(result).to eq("end_turn")
  end

  it "reuses one job across the session's prompts" do
    expect(factory).to receive(:add_turn_engine_job).once
    events << done_event
    events << done_event

    2.times do
      bridge.prompt(
        session_id: "s1", cwd: "/work",
        blocks: [{ "type" => "text", "text" => "again" }]) { |_update| nil }
    end
  end

  describe "mid-turn steering" do
    # The window is a constructor knob, so this group runs on one short enough
    # for an example to watch it expire without sleeping seconds.
    subject(:bridge) { held_cancel_bridge(0.05) }
    let(:blocks) { [{ "type" => "text", "text" => "hello" }] }
    let(:routed) { Queue.new }
    let(:threads) { [] }

    before do
      allow(registry).to receive(:route_input) { |id, text| routed << [id, text] }
    end

    # A turn thread outlives a FAILED example and would spin on the registry
    # double for the rest of the run, so every thread this group starts is
    # killed on the way out.
    after do
      threads.each { |t| t.kill if t.alive? }
      # A cancel starts a drain thread of its own, and it ends on the round's
      # :done: give it that event before this example's doubles go away.
      sleep 0.1
    end

    def track(thread)
      threads << thread
      thread
    end

    # A live turn parks in wait_turn until an example pushes its done event, so
    # "a turn is live" is exactly "route_input has been called for it".
    def start_turn(session_id = "s1")
      track(Thread.new do
        bridge.prompt(session_id:, cwd: "/work", blocks:) { |_u| nil }
      end)
    end

    def wait_for_live_turn
      200.times do
        begin
          routed.pop(true)
          return
        rescue ThreadError
          sleep 0.01
        end
      end
      raise "the turn never reached its first request"
    end

    # The answer rides a queue because Thread#join returns the THREAD, never
    # the block's value: an example asserts the thread is done, then pops.
    def steer_turn(session_id = "s1", text: "do Y instead")
      updates = []
      answers = Queue.new
      thread = track(Thread.new do
        answers << bridge.prompt(
          session_id:, cwd: "/work",
          blocks: [{ "type" => "text", "text" => text }]) { |u| updates << u }
      end)
      { thread:, updates:, answers: }
    end

    it "routes a prompt that lands mid-turn to the live job and answers at once" do
      turn = start_turn
      wait_for_live_turn

      note = steer_turn
      expect(note[:thread].join(2)).not_to be_nil
      expect(note[:answers].pop(true)).to eq("end_turn")
      expect(factory).to have_received(:add_turn_engine_job).once
      expect(routed.pop).to eq([7, "do Y instead"])
      expect(note[:updates]).to eq([{
        sessionUpdate: "user_message_chunk",
        content: { type: "text", text: "do Y instead" }
      }])

      events << done_event
      turn.join(2)
    end

    it "leaves another session's prompt to wait for the turn lock" do
      turn = start_turn
      wait_for_live_turn
      note = steer_turn("s2")

      expect(note[:thread].join(0.2)).to be_nil
      events << done_event # s1's turn ends
      turn.join(2)
      events << done_event # s2 then runs its OWN turn
      expect(note[:thread].join(2)).not_to be_nil
      expect(note[:answers].pop(true)).to eq("end_turn")
    end

    it "steers a prompt that lands inside the cancel window" do
      turn = start_turn
      wait_for_live_turn
      bridge.cancel("s1")

      note = steer_turn
      # The round it redirects was already answered at the cancel, so THIS
      # prompt is the session's pending one: it waits the round's end.
      expect(note[:thread].join(0.2)).to be_nil
      events << done_event
      expect(note[:thread].join(2)).not_to be_nil

      expect(note[:answers].pop(true)).to eq("end_turn")
      expect(factory).to have_received(:add_turn_engine_job).once
      expect(routed.pop).to eq([7, "do Y instead"])
      expect(worker).not_to have_received(:abort)
      # The redirected round's answer rides the note's own prompt.
      expect(note[:updates].map { |u| u[:sessionUpdate] })
        .to eq(%w[user_message_chunk agent_message_chunk])
      turn.join(2)
    end

    it "settles again over a waiting note and lets the prompt after it steer" do
      # T3 pairs cancel with the next prompt for EVERY mid-turn message, so a
      # cancel with a note waiting is a redirect too: the note is the pending
      # prompt, answered cancelled at once, and the prompt that follows claims
      # the round that runs on.
      turn = start_turn
      wait_for_live_turn
      bridge.cancel("s1")

      note = steer_turn
      expect(note[:thread].join(0.2)).to be_nil # it waits for the round's end
      bridge.cancel("s1")
      note2 = steer_turn(text: "do Z instead")

      expect(note[:thread].join(2)).not_to be_nil
      expect(note[:answers].pop(true)).to eq("cancelled")
      expect(note2[:thread].join(0.2)).to be_nil # the round runs on under it
      expect(worker).not_to have_received(:abort)
      events << done_event
      expect(note2[:thread].join(2)).not_to be_nil
      expect(note2[:answers].pop(true)).to eq("end_turn")
      expect(routed.pop(true)).to eq([7, "do Y instead"])
      expect(routed.pop(true)).to eq([7, "do Z instead"])
      turn.join(2)
    end

    it "aborts after the window when a second cancel gets no prompt" do
      turn = start_turn
      wait_for_live_turn
      bridge.cancel("s1")

      note = steer_turn
      expect(note[:thread].join(0.2)).to be_nil # it waits for the round's end
      expect(worker).to receive(:abort)
      bridge.cancel("s1") # a real STOP: no prompt follows the cancel

      expect(note[:thread].join(2)).not_to be_nil
      expect(note[:answers].pop(true)).to eq("cancelled")
      turn.join(2)
    end

    it "runs the prompt after the cancel window as a turn of its own" do
      turn = start_turn
      wait_for_live_turn
      expect(worker).to receive(:abort)
      bridge.cancel("s1")
      sleep 0.2 # the window expired: the turn was aborted and is no longer live

      note = steer_turn
      expect(note[:thread].join(0.2)).to be_nil
      events << done_event
      turn.join(2)
      events << done_event
      expect(note[:thread].join(2)).not_to be_nil
      expect(note[:answers].pop(true)).to eq("end_turn")
    end

    it "runs the next prompt as a turn once the live one ended" do
      turn = start_turn
      wait_for_live_turn
      steer_turn[:thread].join(2)
      events << done_event
      turn.join(2)

      events << done_event
      expect(bridge.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil })
        .to eq("end_turn")
    end
  end

  # The threads a cancel starts carry the session's name, and so does the thread
  # a request runs on: SessionLogger stamps a line with the calling thread's
  # name and stamps NOTHING for a thread that set none, so the stamp is the only
  # attribution those lines have. A name is observable, so the examples assert
  # it rather than the text a thread happens to write.
  describe "the threads named for a session" do
    subject(:bridge) { held_cancel_bridge(0.05) }
    let(:blocks) { [{ "type" => "text", "text" => "hello" }] }
    let(:routed) { Queue.new }
    let(:threads) { [] }

    before do
      allow(registry).to receive(:route_input) { |id, text| routed << [id, text] }
    end

    # A turn thread outlives a FAILED example and would spin on the registry
    # double for the rest of the run.
    after do
      threads.each { |t| t.kill if t.alive? }
      sleep 0.1
    end

    def start_turn(session_id = "s1")
      track(Thread.new do
        bridge.prompt(session_id:, cwd: "/work", blocks:) { |_u| nil }
      end)
    end

    def track(thread)
      threads << thread
      thread
    end

    def wait_for_live_turn
      200.times do
        begin
          routed.pop(true)
          return
        rescue ThreadError
          sleep 0.01
        end
      end
      raise "the turn never reached its first request"
    end

    # Polls rather than sleeping a fixed span: the thread under test is another
    # thread, and an example must not race it.
    def await(queue)
      500.times do
        return queue.pop(true) unless queue.empty?

        sleep 0.01
      end
      raise "timed out waiting for the thread name"
    end

    it "names the drain thread after the session it serves" do
      seen = Queue.new
      turn = track(Thread.new do
        bridge.prompt(session_id: "s1", cwd: "/work", blocks:) do |_update|
          seen << Thread.current.name
        end
      end)
      wait_for_live_turn
      bridge.cancel("s1")
      events << done_event

      expect(await(seen)).to eq("acp-s1-drain")
      turn.join(2)
    end

    it "names the window threads after the sessions they serve" do
      seen = Queue.new
      allow(worker).to receive(:abort) { seen << Thread.current.name }
      # No done event here: the round ends on the abort, which is what is
      # watched, and a drain left without its :done would outlive the example.
      %w[s1 s2].each do |session_id|
        turn = start_turn(session_id)
        wait_for_live_turn
        bridge.cancel(session_id)

        expect(await(seen)).to eq("acp-#{session_id}-window")
        turn.join(2)
      end
    end
  end

  describe "consent asked of the client" do
    let(:blocks) { [{ "type" => "text", "text" => "hello" }] }
    let(:asked) { Queue.new }
    let(:picked) { { "outcome" => { "outcome" => "selected", "optionId" => "option-1" } } }
    let(:request) do
      ->(method, params) do
        asked << [method, params]
        picked
      end
    end
    let(:client) do
      described_class.new(registry:, turn_engine_factory: factory, file_list:, logger:, request:)
    end

    def option(title, value)
      UI::Dialog::Option.new(title:, value:)
    end

    def grant
      UI::Dialog.new(
        title: "Access requested (delete): tmp/x",
        options: [option("Allow", :flat), option("Allow only this file", :file)],
        logger: nil)
    end

    def request_event(dialog)
      { job: 7, type: :__request__, kind: :dialog, dialog: }
    end

    def turn(dialog)
      events << request_event(dialog)
      events << done_event
      client.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }
    end

    it "answers the dialog with the option the client picked" do
      expect(worker).to receive(:respond).with(:file)
      turn(grant)

      method, params = asked.pop
      expect(method).to eq("session/request_permission")
      expect(params[:sessionId]).to eq("s1")
      expect(params[:options].map { |o| o[:name] })
        .to eq(["Allow", "Allow only this file", "Cancel"])
    end

    it "names the tool call the turn already reported" do
      events << { job: 7, type: :tool_call,
                  content: { phase: :start, call_id: "c1", name: "file.delete" } }
      turn(grant)

      _method, params = asked.pop
      expect(params[:toolCall][:toolCallId]).to eq("tool-call-1")
      expect(params[:toolCall][:kind]).to eq("delete")
    end

    it "declines a dialog that takes a typed answer" do
      logger = double("logger", info: nil, warn: nil)
      typed_bridge = described_class.new(
        registry:, turn_engine_factory: factory, file_list:, logger:, request:)
      typed = UI::Dialog.new(
        title: "Which one?", free_text: true,
        options: [option("A", :a)], logger: nil)
      expect(worker).to receive(:respond).with(UI::Dialog::CLIENT_FAILURE)
      events << request_event(typed)
      events << done_event
      typed_bridge.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(logger).to have_received(:warn).with(/no form elicitation/)
      expect(asked).to be_empty
    end

    it "declines when there is no client channel to ask" do
      logger = double("logger", info: nil, warn: nil)
      channelless = described_class.new(
        registry:, turn_engine_factory: factory, file_list:, logger:)
      expect(worker).to receive(:respond).with(UI::Dialog::CLIENT_FAILURE)
      events << request_event(grant)
      events << done_event
      channelless.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(logger).to have_received(:warn).with(/\(no client channel\)/)
      expect(asked).to be_empty
    end

    # A client that cannot answer is a CLIENT failure (a distinct denial, never
    # an approval) - and still never a failed turn.
    it "takes a client that cannot answer as a client failure, not a failed turn" do
      broken = described_class.new(
        registry:, turn_engine_factory: factory, file_list:, logger:,
        request: ->(_method, _params) { raise "method not found" })
      expect(worker).to receive(:respond).with(UI::Dialog::CLIENT_FAILURE)
      events << request_event(grant)
      events << done_event

      stop = broken.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(stop).to eq("end_turn")
    end

    # A force-stop can end the worker between the ask and the answer (#797):
    # the nil-guarded respond paths take the answer or the decline for a job
    # whose worker is gone without raising.
    it "takes an answer for a job whose worker is already gone without raising" do
      allow(job).to receive(:worker).and_return(nil)

      expect(turn(grant)).to eq("end_turn")
    end

    it "takes a decline for a job whose worker is already gone without raising" do
      allow(job).to receive(:worker).and_return(nil)
      events << request_event(grant)
      events << done_event

      stop = bridge.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(stop).to eq("end_turn")
    end
  end

  describe "elicitation asked of the client" do
    let(:blocks) { [{ "type" => "text", "text" => "hello" }] }
    let(:asked) { Queue.new }
    let(:picked) { { "action" => "accept", "content" => { "answer" => "Aggressive" } } }
    let(:request) do
      ->(method, params) do
        asked << [method, params]
        picked
      end
    end
    let(:client) do
      described_class.new(registry:, turn_engine_factory: factory, file_list:, logger:, request:)
                     .tap { |b| b.elicitation_form_supported = true }
    end

    def option(title, value)
      UI::Dialog::Option.new(title:, value:)
    end

    def request_event(dialog)
      { job: 7, type: :__request__, kind: :dialog, dialog: }
    end

    def typed_dialog
      UI::Dialog.new(
        title: "Which approach?",
        options: [option("Conservative", :conservative), option("Aggressive", :aggressive)],
        free_text: true,
        logger: nil)
    end

    it "sends a typed-answer dialog as a form and answers with the pick" do
      expect(worker).to receive(:respond).with(:aggressive)
      events << request_event(typed_dialog)
      events << done_event
      client.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      method, params = asked.pop
      expect(method).to eq("elicitation/create")
      expect(params[:mode]).to eq("form")
      expect(params.dig(:requestedSchema, :properties, "answer", :enum))
        .to eq(["Conservative", "Aggressive", "Cancel"])
    end

    it "declines a typed-answer dialog when the client has no form" do
      plain = described_class.new(registry:, turn_engine_factory: factory, file_list:, logger:, request:)
      expect(worker).to receive(:respond).with(UI::Dialog::CLIENT_FAILURE)
      events << request_event(typed_dialog)
      events << done_event
      plain.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(asked).to be_empty
    end

    it "declines a several-pick dialog even with a form available" do
      multi = UI::Dialog.new(
        title: "Pick some",
        options: [option("a", :a), option("b", :b)],
        multi_select: true,
        logger: nil)
      expect(worker).to receive(:respond).with(UI::Dialog::CLIENT_FAILURE)
      events << request_event(multi)
      events << done_event
      client.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(asked).to be_empty
    end

    # #804: the reason names the gate that actually declined. Several picks block
    # BOTH surfaces, so a dialog declined for them must not read as a typed answer.
    it "logs the picks, not a typed answer, as a several-pick decline's reason" do
      log = double("logger", info: nil, warn: nil)
      multi_client = described_class.new(
        registry:, turn_engine_factory: factory, file_list:, logger: log, request:)
      multi = UI::Dialog.new(
        title: "Pick some",
        options: [option("a", :a), option("b", :b)],
        multi_select: true, free_text: true,
        logger: nil)
      expect(worker).to receive(:respond).with(UI::Dialog::CLIENT_FAILURE)
      events << request_event(multi)
      events << done_event
      multi_client.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(log).to have_received(:warn).with(/\(takes several picks\)/)
      expect(asked).to be_empty
    end

    it "logs whether the client advertised form-mode elicitation" do
      log = double("logger", info: nil, warn: nil)
      client = described_class.new(
        registry:, turn_engine_factory: factory, file_list:, logger: log, request:)
      client.elicitation_form_supported = true
      client.elicitation_form_supported = nil

      expect(log).to have_received(:info).with(/form-mode elicitation: true/)
      expect(log).to have_received(:info).with(/form-mode elicitation: false/)
    end
  end

  describe "a sub-agent's request" do
    let(:blocks) { [{ "type" => "text", "text" => "hello" }] }
    let(:asked) { Queue.new }
    let(:picked) { { "outcome" => { "outcome" => "selected", "optionId" => "option-1" } } }
    let(:request) do
      ->(method, params) do
        asked << [method, params]
        picked
      end
    end
    let(:client) do
      described_class.new(registry:, turn_engine_factory: factory, file_list:, logger:, request:)
    end
    let(:asker_worker) { double("asker_worker", respond: nil) }
    let(:asker) do
      instance_double(Job, id: 42, worker: asker_worker, awaiting?: true)
    end

    before do
      allow(registry).to receive(:job) { |id| { 7 => job, 42 => asker }[id] }
    end

    def option(title, value)
      UI::Dialog::Option.new(title:, value:)
    end

    def grant
      UI::Dialog.new(
        title: "Access requested (delete): tmp/x",
        options: [option("Allow", :flat), option("Allow only this file", :file)],
        logger: nil)
    end

    it "answers a sub-agent's dialog and routes the pick to the ASKING job" do
      expect(asker_worker).to receive(:respond).with(:file)
      expect(worker).not_to receive(:respond)
      events << { job: 42, type: :__request__, kind: :dialog, dialog: grant }
      events << done_event

      client.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      method, params = asked.pop
      expect(method).to eq("session/request_permission")
      expect(params[:sessionId]).to eq("s1")
    end

    it "sends a sub-agent's typed-answer dialog as a form" do
      forms = Queue.new
      form_client = described_class.new(
        registry:, turn_engine_factory: factory, file_list:, logger:,
        request: ->(method, _params) do
          forms << method
          { "action" => "accept", "content" => { "answer" => "Aggressive" } }
        end)
      form_client.elicitation_form_supported = true
      typed = UI::Dialog.new(
        title: "Which approach?",
        options: [option("Conservative", :conservative),
                  option("Aggressive", :aggressive)],
        free_text: true,
        logger: nil)
      expect(asker_worker).to receive(:respond).with(:aggressive)
      events << { job: 42, type: :__request__, kind: :dialog, dialog: typed }
      events << done_event

      form_client.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(forms.pop).to eq("elicitation/create")
    end

    it "declines a sub-agent dialog no channel can carry on the asking job" do
      multi = UI::Dialog.new(
        title: "Pick some",
        options: [option("a", :a), option("b", :b)],
        multi_select: true,
        logger: nil)
      expect(asker_worker).to receive(:respond).with(UI::Dialog::CLIENT_FAILURE)
      events << { job: 42, type: :__request__, kind: :dialog, dialog: multi }
      events << done_event

      client.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(asked).to be_empty
    end

    it "drops a request from a job the registry no longer knows" do
      logger = double("logger", info: nil, warn: nil)
      logged = described_class.new(
        registry:, turn_engine_factory: factory, file_list:, logger:, request:)
      events << { job: 99, type: :__request__, kind: :dialog }
      events << done_event

      stop = logged.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(stop).to eq("end_turn")
      expect(logger).to have_received(:warn).with(/no such job/)
    end
  end

  describe "the turn's session/update stream" do
    let(:blocks) { [{ "type" => "text", "text" => "hello" }] }

    def turn
      collected = []
      stop = bridge.prompt(
        session_id: "s1", cwd: "/work", blocks:) { |u| collected << u }
      [stop, collected]
    end

    it "reports tool activity and each round's text as it arrives" do
      events << { job: 7, type: :tool_call, origin: "file.read",
                  content: { phase: :start, call_id: "c1", name: "file.read" } }
      events << { job: 7, type: :tool_call, origin: "file.read",
                  content: { phase: :end, call_id: "c1", name: "file.read",
                             succeeded: true, text: "42 lines" } }
      events << { job: 7, type: :response, origin: :session_manager,
                  content: "read it" }
      events << done_event

      stop, collected = turn

      expect(stop).to eq("end_turn")
      expect(collected.map { |u| u[:sessionUpdate] }).to eq(
        %w[tool_call tool_call_update agent_message_chunk])
      expect(collected.last[:content][:text]).to eq("read it")
    end

    it "does not repeat the answer when the rounds already sent it" do
      events << { job: 7, type: :response, content: "hi there" }
      events << done_event

      _stop, collected = turn

      expect(collected.size).to eq(1)
    end

    it "keeps another job's tool activity out of the session" do
      events << { job: 99, type: :tool_call,
                  content: { phase: :start, call_id: "c1", name: "file.read" } }
      events << done_event

      _stop, collected = turn

      expect(collected.map { |u| u[:sessionUpdate] })
        .to eq(["agent_message_chunk"])
    end

    it "closes a call left open on a cancelled turn as failed" do
      collected = []
      turn_thread = Thread.new do
        bridge.prompt(session_id: "s1", cwd: "/work", blocks:) do |u|
          collected << u
        end
      end
      sleep 0.05
      bridge.cancel("s1")
      # The round runs on under the drain the cancel started: a call it opens
      # and never answers is closed by the turn's end - failed, not completed.
      events << { job: 7, type: :tool_call, origin: "file.read",
                  content: { phase: :start, call_id: "c1", name: "file.read" } }
      events << done_event
      turn_thread.join(2)
      sleep 0.2 # the drain serves the round's :done

      closed = collected.find { |u| u[:sessionUpdate] == "tool_call_update" }
      expect(closed[:status]).to eq("failed")
    end
  end

  describe "MCP servers" do
    let(:servers) do
      [{ name: "remote-fs", command: "/bin/mcp-fs", args: [], env: {} }]
    end
    let(:blocks) { [{ "type" => "text", "text" => "hello" }] }

    it "registers the session's servers before the job is built" do
      expect(factory).to receive(:register_mcp_servers).with(servers).ordered
        .and_return(servers)
      expect(factory).to receive(:add_turn_engine_job).ordered
        .with(kind: :main, launch: :spawn, base_file_list: file_list,
              resume_data: nil)
        .and_return(job)
      events << done_event

      bridge.prompt(session_id: "s1", cwd: "/work", blocks:, mcp_servers: servers) do
        |_update| nil
      end
    end

    it "registers nothing when the session declares no servers" do
      allow(factory).to receive(:register_mcp_servers)
      events << done_event
      prompt_text

      expect(factory).not_to have_received(:register_mcp_servers)
    end

    it "registers once, on the session's first prompt only" do
      expect(factory).to receive(:register_mcp_servers).once.and_return(servers)
      events << done_event
      events << done_event

      2.times do
        bridge.prompt(session_id: "s1", cwd: "/work", blocks:, mcp_servers: servers) do
          |_update| nil
        end
      end
    end

    it "logs what the session declared" do
      logger = double("logger", info: nil, warn: nil)
      logged = described_class.new(
        registry:, turn_engine_factory: factory, file_list:, logger:)
      allow(factory).to receive(:register_mcp_servers).and_return(servers)
      events << done_event

      logged.prompt(session_id: "s1", cwd: "/work", blocks:, mcp_servers: servers) do
        |_update| nil
      end

      expect(logger).to have_received(:info)
        .with(/declares 1 MCP server\(s\) \(remote-fs\)/)
    end
  end

  describe "config options" do
    let(:blocks) { [{ "type" => "text", "text" => "hello" }] }

    it "offers nothing when the run declares no profiles" do
      bare = double("factory")
      allow(bare).to receive(:settings)
        .and_return(SystemSettings.from_options({}))
      allow(bare).to receive(:locator).and_return(locator)
      bare_bridge = described_class.new(
        registry:, turn_engine_factory: bare, file_list:, logger:)

      expect(bare_bridge.config_options).to eq([])
    end

    it "lists the profiles as one model select, defaulting to the run's" do
      option = bridge.config_options.first

      expect(option[:id]).to eq("model")
      expect(option[:category]).to eq("model")
      expect(option[:type]).to eq("select")
      expect(option[:currentValue]).to eq("fast")
      expect(option[:options]).to eq([
        { value: "fast", name: "fast", description: "fast-model" },
        { value: "strong", name: "strong", description: "strong-model" }
      ])
    end

    it "opens a session without building its job" do
      bridge.open_session("s1", "/work", [])

      expect(factory).not_to have_received(:add_turn_engine_job)
      expect(bridge.config_options("s1").first[:currentValue]).to eq("fast")
    end

    it "registers an opened session's servers at open time" do
      servers = [{ name: "fs", command: "/bin/mcp-fs", args: [], env: {} }]
      expect(factory).to receive(:register_mcp_servers)
        .with(servers).and_return(servers)

      bridge.open_session("s1", "/work", servers)

      expect(factory).not_to have_received(:add_turn_engine_job)
    end

    it "switches a live job's profile and answers with the full list" do
      events << done_event
      bridge.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(session_manager).to receive(:switch_profile).with("strong")
      result = bridge.set_config_option("s1", "model", "strong")

      expect(result.first[:currentValue]).to eq("strong")
    end

    it "applies a model chosen before the job exists at build time" do
      bridge.open_session("s1", "/work", [])
      bridge.set_config_option("s1", "model", "strong")

      expect(session_manager).to receive(:switch_profile).with("strong")
      events << done_event
      bridge.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }
    end

    it "follows the job's live profile when the client chose nothing" do
      allow(model_config).to receive(:active_profile_id).and_return("strong")
      events << done_event
      bridge.prompt(session_id: "s1", cwd: "/work", blocks:) { |_u| nil }

      expect(bridge.config_options("s1").first[:currentValue]).to eq("strong")
    end

    it "rejects an unknown session, option id and profile value" do
      expect { bridge.set_config_option("nope", "model", "fast") }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INVALID_PARAMS) }

      bridge.open_session("s1", "/work", [])
      expect { bridge.set_config_option("s1", "mode", "fast") }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INVALID_PARAMS) }
      expect { bridge.set_config_option("s1", "model", "nope") }
        .to raise_error(Acp::Error) { |e| expect(e.code).to eq(Acp::INVALID_PARAMS) }
    end
  end

  describe "session/load" do
    # The conversation as it sits on disk: hashes. A session holds ENTRIES (#803).
    let(:chain) { [{ role: "user", content: "hello" }] }
    let(:blocks) { [{ "type" => "text", "text" => "hello" }] }
    let(:updates) { [] }

    # The two files an ACP run leaves behind as its turns end: the job's own
    # record and its chain. A killed run has these and no system.json.
    def save_run(session_id, job_id, messages)
      dir = File.join(
        workdir, SessionLocator::SESSIONS_DIR, session_id,
        SessionLocator::JOBS_DIR, job_id.to_s)
      FileUtils.mkdir_p(dir)
      File.write(
        File.join(dir, SessionLocator::SESSION_FILE),
        JSON.generate({ "kind" => "main" }))
      File.write(
        File.join(dir, SessionLocator::MESSAGES_FILE), JSON.generate(messages))
    end

    def map_path(run_id)
      File.join(
        workdir, SessionLocator::SESSIONS_DIR, run_id, "acp.json")
    end

    before do
      old = SessionLocator.new(workdir, session_id: "aaaa01")
      Acp::SessionStore.new(locator: old, logger:).remember("s1", 3)
      save_run("aaaa01", 3, chain)
      allow(turn_engine).to receive(:session)
        .and_return(double("session",
                           chain: [{ role: "system" }, *chain].map { |m| Chain::Message.from_h(m) }))
    end

    it "builds the job with the saved conversation and replays it" do
      expect(factory).to receive(:add_turn_engine_job)
        .with(kind: :main, launch: :spawn, base_file_list: file_list,
              resume_data: hash_including(messages: chain))
        .and_return(job)

      bridge.load_session("s1", "/work", []) { |update| updates << update }

      expect(updates).to eq([{
        sessionUpdate: "user_message_chunk",
        content: { type: "text", text: "hello" }
      }])
    end

    it "answers again for a session it already holds, without rebuilding" do
      expect(factory).to receive(:add_turn_engine_job).once
        .with(kind: :main, launch: :spawn, base_file_list: file_list,
              resume_data: hash_including(messages: chain))
        .and_return(job)

      bridge.load_session("s1", "/work", []) { |_u| nil }
      bridge.load_session("s1", "/work", []) { |_u| nil }
    end

    it "maps the job it built, so the next restart finds it again" do
      expect(factory).to receive(:add_turn_engine_job)
        .with(kind: :main, launch: :spawn, base_file_list: file_list,
              resume_data: anything)
        .and_return(job)

      bridge.load_session("s1", "/work", []) { |_u| nil }

      expect(JSON.parse(File.read(map_path("run1"))))
        .to eq({ "s1" => { "job_id" => 7 } })
    end

    it "maps a new session's job as soon as it is built" do
      events << done_event
      bridge.prompt(session_id: "s9", cwd: "/work", blocks:) { |_u| nil }

      expect(JSON.parse(File.read(map_path("run1"))))
        .to eq({ "s9" => { "job_id" => 7 } })
    end

    it "refuses an id this turn_engine never mapped" do
      expect { bridge.load_session("gone", "/work", []) }
        .to raise_error(Acp::Error) do |e|
          expect(e.code).to eq(Acp::RESOURCE_NOT_FOUND)
        end
    end

    it "refuses a mapped id whose saved run is gone" do
      FileUtils.rm_rf(File.join(workdir, SessionLocator::SESSIONS_DIR, "aaaa01"))

      expect { bridge.load_session("s1", "/work", []) }
        .to raise_error(Acp::Error) do |e|
          expect(e.code).to eq(Acp::RESOURCE_NOT_FOUND)
        end
    end
  end
end