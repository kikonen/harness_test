# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require 'logger'
require 'spec_helper'
require 'file_list'
require 'system_settings'
require 'tool_registry'
require 'session'
require 'session_file_cache'
require 'session_logger'
require 'tool_call_runner'
require 'tool_call_ports'
require 'model_config'
require 'job_registry'

# The tool-call half of a turn, tested at ITS OWN seam (issue #582): a fixture
# supplies the ports and no TurnEngine is built, which is the point of the cut -
# this behavior no longer needs the harness to be exercised.
RSpec.describe ToolCallRunner do
  def build_fixture(options = {})
    workdir = Dir.mktmpdir('tool-call-spec')
    (@workdirs ||= []) << workdir
    log_dir = File.join(workdir, ".harness", "sessions", "spec")
    FileUtils.mkdir_p(File.dirname(log_dir))
    logger = SessionLogger.build(log_dir)
    settings = SystemSettings.from_options(options)
    registry = ToolRegistry.new
    session  = Session.new("system prompt", file_cache: SessionFileCache.new)
    locator  = SessionLocator.new(workdir, session_id: "spec")
    spill    = ResultSpill.new(locator, job_id: 0)
    fixture  = Struct.new(:workdir, :log_path, :logger, :settings, :tool_registry,
                          :session, :client, :model_config, :file_list, :result_spill,
                          :tools_payload).new(
      workdir, log_dir, logger, settings, registry, session, nil,
      ModelConfig.new(options), FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)), spill,
      registry.to_openai
    )
    ports = ToolCallPorts.new(
      logger: logger,
      settings: settings,
      tool_registry: registry,
      session: session,
      model_config: ModelConfig.new(options),
      file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
      spill_reader: nil,
      result_spill: -> { spill },
      text_tool_call_parser: nil,
      tool_wait_suffix: -> { nil },
      client: -> { nil }
    )
    [fixture, ports]
  end

  after do
    Array(@workdirs).each { |d| FileUtils.remove_entry(d) if File.directory?(d) }
  end

  # One fixture per example, with the runner and ports already wired.
  let(:pair)    { build_fixture }
  let(:fixture) { pair[0] }
  let(:ports)   { pair[1] }
  let(:runner)  { described_class.new(logger: fixture.logger) }

  # A worker always runs on a registry + job (#286); an un-started one is enough
  # to capture Worker.emit events.
  def emit_task
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    job = registry.add_job(kind: :main)
    Worker.new(registry:, job:, logger: Logger.new(File::NULL))
  end

  def drain_outbox(task)
    ms = []
    loop do
      m = task.poll(0)
      break unless m
      ms << m
    end
    ms
  end

  describe '#emit_step (issue #131)' do
    # The roles emit_step is allowed to emit (issue #146).
    let(:step_roles) { %i[step_label plan interstitial tool_plan] }
    let(:task) { emit_task }
    around do |example|
      @old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      example.run
    ensure
      Thread.current[:harness_worker] = @old_current
    end
    let(:drained_lines) { drain_outbox(task).map { |m| m[:content] } }

    let(:message) do
      {
        reasoning: 'First I will inspect the spinner, then run the specs.',
        tool_calls: [
          { id: 'c1', function: { name: 'file.read', arguments: '{"path":"lib/ui/spinner.rb"}' } },
          { id: 'c2', function: { name: 'shell.run', arguments: '{"command":"bundle exec rspec"}' } }
        ]
      }
    end

    it 'emits the step number, a digest of the reasoning and the tools called' do
      runner.emit_step(message, ports)
      events = drain_outbox(task)
      lines = events.map { |m| m[:content] }

      # Content is the ROLE the emitter stated; the pattern ('step ',
      # 'plan:  ') belongs to UI::Renderer, so it is asserted here on the
      # rendered line (spec/lib/ui/renderer_spec.rb covers the labels).
      step = events.find { |m| m[:type] == :step_label }[:content]
      expect(step[:number]).to eq(1)
      # The count is the number of tool calls in this step.
      expect(step[:calls]).to eq(2)
      expect(lines).to include('First I will inspect the spinner, then run the specs.')
      expect(lines).to include('file.read, shell.run')
    end

    # issue #591: the CAPPED turn iteration rides the step data beside the
    # uncapped job-wide number; without the keywords nothing rides (old shape).
    it 'carries the turn iteration and its cap when given' do
      runner.emit_step(message, ports, iteration: 7, max_iteration: 200)
      step = drain_outbox(task).find { |m| m[:type] == :step_label }[:content]

      expect(step[:number]).to eq(1)
      expect(step[:iteration]).to eq(n: 7, max: 200)
    end

    it 'carries no iteration key when the loop does not report one' do
      runner.emit_step(message, ports)
      step = drain_outbox(task).find { |m| m[:type] == :step_label }[:content]

      expect(step[:iteration]).to be_nil
    end

    # issue #577: the step number is a job-wide monotonic counter, not the
    # per-call_llm loop counter - repeated emit_step calls never repeat a number
    # and never go backwards, so a turn that restarts cannot re-issue a step.
    it 'numbers steps monotonically across repeated calls (issue #577)' do
      numbers = 3.times.map do
        runner.emit_step(message, ports)
        drain_outbox(task).find { |m| m[:type] == :step_label }[:content][:number]
      end

      expect(numbers).to eq([1, 2, 3])
    end

    it 'falls back to message content when there is no reasoning' do
      msg = { reasoning: nil, content: 'checking the test suite',
              tool_calls: [{ id: 'c1', function: { name: 'shell.run', id: 'shell.run' } }] }

      runner.emit_step(msg, ports)
      lines = drained_lines

      expect(lines).to include('checking the test suite')
      expect(lines).to include('shell.run')
    end

    it 'emits the reasoning digest and the interstitial as distinct roles' do
      runner.emit_step(message, ports)
      rendered = drain_outbox(task).map { |m| UI::Renderer.new.line(type: m[:type], content: m[:content]) }

      expect(rendered).to include('plan:  First I will inspect the spinner, then run the specs.')
      expect(rendered).not_to include(a_string_matching(/>>>/))
      expect(rendered).not_to include(a_string_matching(/\|\|\|/))
    end

    it 'emits only the tool line when there is no reasoning text at all' do
      msg = { reasoning: nil, content: nil,
              tool_calls: [{ id: 'c1', function: { name: 'file.search', id: 'file.search' } }] }

      runner.emit_step(msg, ports)
      lines = drained_lines

      expect(lines).to include('file.search')
    end

    it 'emits only the step roles - no spinner pause/resume (drain loop owns that)' do
      runner.emit_step(message, ports)

      types = drain_outbox(task).map { |m| m[:type] }
      expect(types - step_roles).to be_empty
      expect(types).not_to include(:progress_pause, :progress_resume, :spinner_detail)
    end

    it 'emits nothing when disabled via HARNESS_STEP_DISPLAY=off' do
      original = ENV['HARNESS_STEP_DISPLAY']
      ENV['HARNESS_STEP_DISPLAY'] = 'off'

      begin
        runner.emit_step(message, ports)

        expect(drain_outbox(task)).to be_empty
      ensure
        ENV['HARNESS_STEP_DISPLAY'] = original
      end
    end

    # issue #586: the step line carries the context burned when the step started, so a
    # step is evidence of WHEN context was spent, not only what the spinner showed between steps.
    describe 'context in the step data (issue #586)' do
      it 'reports the context percentage against the model window' do
        pair2 = build_fixture(num_ctx: 1000)
        ports2   = pair2[1]
        runner2  = described_class.new(logger: pair2[0].logger)
        pair2[0].session.add_user('x' * 400)

        runner2.emit_step(message, ports2)
        ctx = drain_outbox(task).find { |m| m[:type] == :step_label }[:content][:context]

        expect(ctx[:window]).to eq(1000)
        expect(ctx[:tokens]).to be_a(Integer)
        expect(ctx[:pct]).to eq((ctx[:tokens].to_f / 1000 * 100).round)
      end

      it 'reports no context when the session has nothing measured yet' do
        runner.emit_step(message, ports)
        ctx = drain_outbox(task).find { |m| m[:type] == :step_label }[:content][:context]

        expect(ctx).to be_nil
      end

      it 'logs the percentage so context burn is answerable from the session log' do
        pair2   = build_fixture(num_ctx: 1000)
        ports2  = pair2[1]
        runner2 = described_class.new(logger: pair2[0].logger)
        pair2[0].session.add_user('x' * 400)

        runner2.emit_step(message, ports2)

        expect(File.read(pair2[0].log_path)).to match(/step 1 ctx \d+%/)
      end
    end
  end

  describe '#execute spinner_detail (issue #40)' do
    let(:task) { emit_task }
    around do |example|
      @old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      example.run
    ensure
      Thread.current[:harness_worker] = @old_current
    end

    let(:fake_tool) do
      Class.new(Tool) do
        def execute(_args)
          'ok'
        end
      end.new(name: 'ui.notify', description: 'fake', parameters: {}, logger: Logger.new(File::NULL))
    end

    # issue #362: a wait is announced by whoever starts it, and the tool round
    # IS a wait (a slow command, a consent dialog). Without this re-point the
    # drain loop replays the LLM request line that already finished, so a
    # 40-second shell.run reads as if the model were still generating.
    it 're-points the spinner with the tool name before the tool runs' do
      ports.tool_registry.register(fake_tool)
      call = { id: 'c1', function: { name: 'ui.notify', arguments: '{}' } }

      expect(runner.execute(call, ports)).to eq('ok')

      details = drain_outbox(task).select { |m| m[:type] == :spinner_detail }
      expect(details.size).to eq(1)
      # The origin is the emitter's symbol (the buffer records who spoke).
      expect(details.first[:origin]).to eq(:turn_engine)
      expect(details.first[:content][:message]).to eq('ui.notify')
      # A tool round has no request in flight, so it carries no rate segment -
      # the suffix is the live context estimate, not a tok/s number.
      expect(details.first[:content][:suffix]).to respond_to(:call)
    end

    # The spinner line is ONE line, and tool arguments are model-supplied text
    # that must never be echoed onto it.
    it 'names the tool only - never its arguments' do
      ports.tool_registry.register(fake_tool)
      long  = { id: 'c1', function: { name: 'ui.notify',
                                      arguments: JSON.dump(text: 'x' * 500) } }

      runner.execute(long, ports)

      detail = drain_outbox(task).find { |m| m[:type] == :spinner_detail }
      expect(detail[:content][:message]).to eq('ui.notify')
    end

    # issue #257: the tool result goes straight back into the message chain,
    # so an undecodable byte in it made the next JSON.generate (the request
    # body AND the session save) raise JSON::GeneratorError - and the failure
    # was invisible because the save that should record it died on the same
    # byte. #execute normalizes what enters the chain.
    it 'normalizes a tool result that carries an invalid byte' do
      bad = [0xE2, 0x90].pack('C*').force_encoding(Encoding::UTF_8)
      raw_tool = Class.new(Tool) do
        define_method(:execute) { |_args| bad }
      end.new(name: 'ui.notify', description: 'fake', parameters: {}, logger: Logger.new(File::NULL))
      ports.tool_registry.register(raw_tool)

      result = runner.execute({ id: 'c1', function: { name: 'ui.notify', arguments: '{}' } }, ports)
      expect(result.valid_encoding?).to be true
      expect(result).to eq('?')
      # What the session save (JSON.generate) choked on before the fix.
      expect { JSON.generate({ 'content' => bad }) }.to raise_error(JSON::GeneratorError)
      expect { JSON.generate({ 'content' => result }) }.not_to raise_error
    end

    it 'does not emit spinner_detail for an unknown tool' do
      call = { id: 'c1', function: { name: 'nope.missing', arguments: '{}' } }

      expect(runner.execute(call, ports)).to include('unknown tool')

      expect(drain_outbox(task).map { |m| m[:type] }).not_to include(:spinner_detail)
    end

    # issue #409: a tool that raises is an unexpected crash - the frames are
    # what explains it, so the log records them (ErrorText.detailed). The
    # string returned to the model stays the one-line label: a backtrace in a
    # tool result is noise it cannot act on, replayed on every request.
    it 'logs a raising tool WITH ITS FRAMES and returns the label to the model' do
      boom_tool = Class.new(Tool) do
        define_method(:execute) { |_args| nil.record }
      end.new(name: 'ui.notify', description: 'fake', parameters: {}, logger: Logger.new(File::NULL))
      ports.tool_registry.register(boom_tool)
      call = { id: 'c1', function: { name: 'ui.notify', arguments: '{}' } }

      result = runner.execute(call, ports)

      expect(result).to eq(
        "error: NoMethodError: undefined method 'record' for nil"
      )
      log = File.read(fixture.log_path)
      expect(log).to include("tool ui.notify failed: " \
                             "NoMethodError: undefined method 'record' for nil")
      expect(log).to include('tool_call_runner_spec.rb')
    end
  end

  # The tool boundary as an event: the console already draws the tool's own
  # status line, so this exists for an ACP client reading the inbox - and it
  # must fire for a tool that RAISES, or the client shows a call that never ends.
  describe '#execute tool_call events' do
    let(:task) { emit_task }
    around do |example|
      @old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      example.run
    ensure
      Thread.current[:harness_worker] = @old_current
    end

    def quiet_tool
      Class.new(Tool) do
        def execute(_args)
          'ok'
        end
      end.new(name: 'ui.notify', description: 'fake', parameters: {},
              logger: Logger.new(File::NULL))
    end

    def raising_tool
      Class.new(Tool) do
        def execute(_args)
          raise 'boom'
        end
      end.new(name: 'ui.notify', description: 'fake', parameters: {},
              logger: Logger.new(File::NULL))
    end

    def call
      { id: 'c1', function: { name: 'ui.notify', arguments: '{}' } }
    end

    def tool_events
      drain_outbox(task).select { |m| m[:type] == :tool_call }
    end

    it 'reports the boundary of a call: a start, then its result' do
      ports.tool_registry.register(quiet_tool)

      expect(runner.execute(call, ports)).to eq('ok')

      events = tool_events
      expect(events.map { |m| m[:content][:phase] }).to eq(%i[start end])
      expect(events.map { |m| m[:content][:call_id] }.uniq.size).to eq(1)
      expect(events.last[:content][:succeeded]).to be(true)
      expect(events.last[:content][:text]).to eq('ok')
    end

    it 'still closes the call when the tool raises' do
      ports.tool_registry.register(raising_tool)

      runner.execute(call, ports)

      expect(tool_events.last[:content][:succeeded]).to be(false)
    end

    it 'pairs two calls of the same tool by their own id' do
      ports.tool_registry.register(quiet_tool)

      2.times { runner.execute(call, ports) }

      expect(tool_events.map { |m| m[:content][:call_id] })
        .to eq(%w[call-1 call-1 call-2 call-2])
    end
  end

  # Some models wrap a call's arguments in an extra top-level "arguments" key,
  # so the tool reads its own parameters as missing (e.g. shell.run gets
  # {"arguments": {"command": ...}} and 'command' is nil). #execute unwraps
  # that envelope through Tool#normalize_arguments before dispatch.
  describe '#execute wrapped arguments envelope' do
    it 'runs a call whose arguments arrived wrapped in an extra arguments key' do
      f, p = build_fixture
      runner = described_class.new(logger: f.logger)
      echo = Class.new(Tool) do
        define_method(:execute) { |args| args["text"] }
      end.new(name: 'test.echo', description: 'echo', parameters: {}, logger: Logger.new(File::NULL))
      p.tool_registry.register(echo)
      wrapped = { 'arguments' => { 'text' => 'echoed' } }
      call = { id: 'c1', function: { name: 'test.echo',
                                     arguments: JSON.generate(wrapped) } }

      expect(runner.execute(call, p)).to eq('echoed')
      expect(File.read(f.log_path))
        .to include("tool test.echo arguments arrived wrapped in an extra 'arguments' key")
    end

    it 'leaves a normal call untouched (no unwrap log line)' do
      f, p = build_fixture
      echo = Class.new(Tool) do
        define_method(:execute) { |args| args["text"] }
      end.new(name: 'test.echo', description: 'echo', parameters: {}, logger: Logger.new(File::NULL))
      p.tool_registry.register(echo)
      call = { id: 'c1', function: { name: 'test.echo', arguments: '{"text":"plain"}' } }

      expect(runner.execute(call, p)).to eq('plain')
      expect(File.read(f.log_path))
        .not_to include("arrived wrapped in an extra 'arguments' key")
    end
  end

  # #658: the batch owner packs per-call state into a generic options bag and the
  # dispatcher splats it into the tool call. The runner names nothing tool-specific;
  # a tool receives only the keywords it declares (an empty bag is no keyword at all,
  # so a tool that declares none is called exactly as before).
  describe '#execute call options bag (#658)' do
    def capture_tool(seen)
      Class.new(Tool) do
        define_method(:execute) do |_args, position: nil|
          seen << position
          'ok'
        end
      end.new(name: 'ui.dialog', description: 'capture', parameters: { properties: {} },
              logger: Logger.new(File::NULL))
    end

    let(:call) { { id: 'c1', function: { name: 'ui.dialog', arguments: '{}' } } }

    it 'splats the slot from the bag into the tool call when the caller set one' do
      seen = []
      ports.tool_registry.register(capture_tool(seen))

      expect(runner.execute(call, ports, options: { position: [2, 3] })).to eq('ok')
      expect(seen).to eq([[2, 3]])
    end

    it 'passes no keyword at all when the bag is empty' do
      seen = []
      ports.tool_registry.register(capture_tool(seen))

      expect(runner.execute(call, ports)).to eq('ok')
      expect(seen).to eq([nil])
    end
  end

  # issue #813: the record of the calls this runner began is what lets the chain
  # repair tell the call that was RUNNING from the ones an interrupt never let
  # reach a tool. A call goes on it when its tool begins and off it when the call
  # returns or fails; an Interrupt unwinds past both, and that leftover IS the
  # record.
  describe '#started_call_ids (issue #813)' do
    # A tool that reads the record while it runs. The runner is a PARAMETER, not a
    # let: a define_method block's self is the tool, so only captured locals reach.
    def watching_tool(seen, owner)
      Class.new(Tool) do
        define_method(:execute) do |_args|
          seen << owner.started_call_ids
          'ok'
        end
      end.new(name: 'test.echo', description: 'echo',
              parameters: { properties: {} }, logger: Logger.new(File::NULL))
    end

    def stopping_tool
      Class.new(Tool) do
        define_method(:execute) { |_args| raise Worker::StopSignal }
      end.new(name: 'test.stopper', description: 'stop',
              parameters: { properties: {} }, logger: Logger.new(File::NULL))
    end

    def call(id, name)
      { id:, function: { name:, arguments: '{}' } }
    end

    it 'names the call on record while its tool runs, and drops it once it returns' do
      seen = []
      ports.tool_registry.register(watching_tool(seen, runner))

      runner.execute(call('c1', 'test.echo'), ports)

      expect(seen).to eq([%w[c1]])
      expect(runner.started_call_ids).to be_empty
    end

    it 'keeps the id of a call an interrupt unwound' do
      ports.tool_registry.register(stopping_tool)
      stopped = call('c1', 'test.stopper')

      expect { runner.execute(stopped, ports) }.to raise_error(Worker::StopSignal)

      expect(runner.started_call_ids).to eq(%w[c1])
    end

    it 'spends the record once the chain has answered the calls' do
      ports.tool_registry.register(stopping_tool)
      expect { runner.execute(call('c1', 'test.stopper'), ports) }
        .to raise_error(Worker::StopSignal)

      runner.clear_started_calls

      expect(runner.started_call_ids).to be_empty
    end
  end

  describe '#capture_note (issue #138)' do
    def note_call(text)
      { id: 'c1', function: { name: 'session.note', arguments: JSON.dump(text: text) } }
    end

    it 'buffers the note when a session.note call succeeds' do
      _, p = build_fixture

      runner.capture_note(note_call('granted read on lib/'), 'ok: noted 19 chars', p)

      expect(p.session.instance_variable_get(:@notes))
        .to eq(['granted read on lib/'])
    end

    it 'does not buffer anything for a different tool' do
      _f, p = build_fixture

      call = { id: 'c1', function: { name: 'file.read', arguments: '{}' } }
      runner.capture_note(call, 'ok: noted 19 chars', p)

      expect(p.session.instance_variable_get(:@notes)).to be_nil
    end

    it 'does not buffer anything when the session.note call failed' do
      _f, p = build_fixture

      runner.capture_note(note_call('should not appear'), 'error: empty note', p)

      expect(p.session.instance_variable_get(:@notes)).to be_nil
    end

    it 'survives a malformed arguments payload without raising' do
      f, p = build_fixture
      runner = described_class.new(logger: f.logger)

      call = { id: 'c1', function: { name: 'session.note', arguments: '{not json' } }

      expect { runner.capture_note(call, 'ok: noted 5 chars', p) }.not_to raise_error
      expect(p.session.instance_variable_get(:@notes)).to be_nil
      # issue #345: the drop is now visible. It used to rescue to nothing, so a
      # session.note whose arguments never arrived was silently not buffered.
      expect(File.read(f.log_path))
        .to include('session.note arguments did not parse')
    end

    it 'does not buffer anything when the result is not a string' do
      _f, p = build_fixture

      runner.capture_note(note_call('nope'), nil, p)

      expect(p.session.instance_variable_get(:@notes)).to be_nil
    end
  end

  # issue #619: the budget + spill a tool result must pass through is exposed as
  # a public seam so a caller that builds its own tool result - a sub-agent's
  # read loop - reuses the SAME cap instead of bypassing it. A sub-agent that
  # reads a big file had no cap on its own chain at all.
  describe '#budget_tool_result (issue #619)' do
    # A self-contained fixture with a clean session layout (the log lives under
    # .harness/logs, so the FIRST spill under .harness/sessions/<id>/jobs never
    # collides with a log file already sitting there) - the shared build_fixture
    # parks its log at sessions/spec, which an actual spill write trips on.
    def cap_ports(output_result_bytes)
      wd = Dir.mktmpdir('cap-spec')
      (@workdirs ||= []) << wd
      locator = SessionLocator.new(wd, session_id: "cap")
      logger  = SessionLogger.build(locator.session_log_path)
      spill   = ResultSpill.new(locator, job_id: 0)
      settings = SystemSettings.from_options(output_result_bytes:)
      ToolCallPorts.new(
        logger:, settings:, tool_registry: ToolRegistry.new,
        session: Session.new("s", file_cache: SessionFileCache.new),
        model_config: ModelConfig.new({}), file_list: FileList.new([], workdir: wd, logger:),
        spill_reader: nil, result_spill: -> { spill }, text_tool_call_parser: nil,
        tool_wait_suffix: -> { nil }, client: -> { nil }
      )
    end

    it 'caps an oversized result and appends the output-too-large notice' do
      p = cap_ports(300)
      huge = Array.new(60) { |i| "needle #{i} #{'x' * 40}" }.join("\n")

      capped = runner.budget_tool_result('file.search', huge, p)

      expect(capped.bytesize).to be < huge.bytesize
      expect(capped).to include('output too large')
      # Head-biased: the first line is kept, a late one is dropped.
      expect(capped).to include('needle 0 ')
      expect(capped).not_to include('needle 59 ')
    end

    # The budget embedded a notice and this side appended one too, so a capped
    # result reached the model with the same "output too large" line twice, and
    # it landed over the byte budget by the length of those notes (issue #606).
    it 'appends exactly one notice and stays inside the byte budget' do
      # A budget that can afford one: the clamp holds room for the notice, so the
      # result the chain receives is inside the limit it was given.
      p = cap_ports(600)
      huge = Array.new(60) { |i| "needle #{i} #{'x' * 40}" }.join("\n")

      capped = runner.budget_tool_result('file.search', huge, p)

      expect(capped.scan('output too large').size).to eq(1)
      expect(capped.bytesize).to be <= 600
      expect(capped).to include('needle 0 ')
    end

    # A cap that grows the result is a trap, not a bound: under a budget the
    # notice cannot fit in, the chain gets the whole text and nothing spills.
    it 'passes a slightly-over result whole rather than enlarging it' do
      p = cap_ports(100)
      text = 'x' * 165

      expect(runner.budget_tool_result('shell.run', text, p)).to eq(text)
    end

    # The WARN line names the size the chain receives. It used to name the bare
    # kept text, understated by the notice - which is the number that read as
    # "165 B capped to 164 B" in the owner's log (issue #606).
    it 'logs the size actually sent, not the kept text alone' do
      p = cap_ports(300)
      huge = Array.new(60) { |i| "needle #{i} #{'x' * 40}" }.join("\n")

      capped = runner.budget_tool_result('file.search', huge, p)

      expect(File.read(fixture.log_path)).to include("capped to #{capped.bytesize} B")
    end

    it 'passes an in-budget result through whole (no notice)' do
      p = cap_ports(300)
      small = "line one\nline two"

      expect(runner.budget_tool_result('file.search', small, p)).to eq(small)
    end

    it 'honours the already-capped file.read mark (no double cap)' do
      p = cap_ports(300)
      marked = "#{ResultSpill::ALREADY_CAPPED_MARK}already capped body"

      expect(runner.budget_tool_result('file.read', marked, p)).to eq('already capped body')
    end
  end
end
