# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'job_registry'
require 'turn_engine'
require 'turn_engine_factory'
require 'file_list'
require 'session_locator'
require 'system_settings'
require 'sub_agent'
require 'stringio'
require 'agent_stats'

# SubAgent (issue #286 Phase 1): the read-only explore round a sub_agent job
# runs. It owns no thread and no reply channel - it runs on the job's own worker
# and its return value is the round's :done result, which the registry turns into
# a delivery into the requester's inbox.
SESSION_ID = 'aaaaaaaa-0000-0000-0000-000000000000'

RSpec.describe SubAgent do
  let(:workdir) { Dir.mktmpdir('sub-agent-spec') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  before { allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true) }

  def registry
    @registry ||= JobRegistry.new(logger: Logger.new(File::NULL))
  end

  def factory
    @factory ||= TurnEngineFactory.new(
      registry:,
      locator: SessionLocator.new(workdir, session_id: SESSION_ID),
      settings: SystemSettings.from_options(
        system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536),
      file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
      logger: Logger.new(File::NULL),
      system_saver: nil)
  end

  # base_file_list: the factory builds a bare FileList for a job otherwise, and a
  # bare one has no grant - a read would ask the MAIN thread for a dialog, which a
  # spec has no main loop to serve.
  def build_job(kind: :sub_agent, requested_by: nil)
    factory.add_turn_engine_job(kind:, requested_by:, base_file_list: granted_list)
  end

  # A job launched a specific way (:explore / :spawn) under a factory whose run
  # settings carry a config sub_agents.limits map, so a spec drives the per-kind
  # round budget from config (#622). The default factory stays for every other
  # example.
  def build_launched(fac, kind: :sub_agent, requested_by: nil, launch: nil)
    fac.add_turn_engine_job(kind:, requested_by:, launch:, base_file_list: granted_list)
  end

  def factory_with(settings_opts)
    TurnEngineFactory.new(
      registry:, locator: SessionLocator.new(workdir, session_id: SESSION_ID),
      settings: SystemSettings.from_options(
        { system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536 }.merge(settings_opts)),
      file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
      logger: Logger.new(File::NULL), system_saver: nil)
  end

  def granted_list
    FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)).tap { |list| list.add_dir(workdir) }
  end

  # A canned LLM reply: one assistant message, no tool round.
  def reply(content)
    { choices: [{ message: { content:, reasoning: nil, tool_calls: nil } }] }
  end

  def tool_call_round(name, arguments)
    { choices: [{ message: { content: nil, reasoning: nil,
                             tool_calls: [{ id: 'c1', function: { name:, arguments: } }] } }] }
  end

  describe 'the round' do
    it 'answers the requester through the job finish the registry drives' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      allow(child.turn_engine.client).to receive(:chat).and_return(reply('the parser lives in lib/x.rb'))

      findings = SubAgent.new(job: child, instruction: 'find the parser').run

      expect(findings).to eq('the parser lives in lib/x.rb')
    end

    it 'runs its own bounded tool loop over its own chain' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      chains = []
      allow(child.turn_engine.client).to receive(:chat) do |messages, **_kwargs|
        chains << messages.dup
        chains.size == 1 ? tool_call_round('file.read', '{"path":"probe.txt"}') : reply('read it: a Job node')
      end

      File.write(File.join(workdir, 'probe.txt'), "job ##{child.id} node")
      findings = SubAgent.new(job: child, instruction: 'read the job model').run

      expect(findings).to eq('read it: a Job node')
      # The tool round happened on THIS chain: the second request saw its result.
      expect(chains.size).to eq(2)
      expect(chains[1].map { |m| m[:role] }).to eq(%w[system user assistant tool])
      # The tool answer is the read result, not an error: the manifest gave this
      # job file.read, and the run's FileList grants it its own project.
      expect(chains[1].last[:content]).to include('node')
    end

    it 'refuses a tool the manifest did not give it' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      chains = []
      allow(child.turn_engine.client).to receive(:chat) do |messages, **_kwargs|
        chains << messages.dup
        chains.size == 1 ? tool_call_round('file.write', '{"path":"x","content":"y"}') : reply('no write tool here')
      end

      findings = SubAgent.new(job: child, instruction: 'try to write').run

      expect(findings).to eq('no write tool here')
      expect(File).not_to exist(File.join(workdir, 'x'))
      # The refused call still answers the chain, so the model learns WHY.
      expect(chains[1].last[:content]).to include('unknown tool')
    end

    it 'caps its own iterations rather than reusing the foreground limit' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      calls = 0
      allow(child.turn_engine.client).to receive(:chat) do |*_args, **_kwargs|
        calls += 1
        tool_call_round('file.info', '{"path":"lib"}')
      end

      round = SubAgent.new(job: child, instruction: 'loop forever', max_iterations: 3)
      findings = round.run

      expect(findings).to include('exceeded max tool iterations (3)')
      expect(calls).to eq(3)
    end

    # issue #622: the launcher tools pass no cap, so the round budget comes from
    # config 'sub_agents.limits' keyed by the job's launch kind. A fixating peer
    # that repeats one search is bounded by the configured number, not the
    # hardcoded constant.
    it 'caps its iterations at the config limit for its launch kind (#622)' do
      fac   = factory_with(sub_agent_limits: { explore: { max_iterations: 2 } })
      main  = build_launched(fac, kind: :main)
      child = build_launched(fac, requested_by: main, launch: :explore)
      calls = 0
      allow(child.turn_engine.client).to receive(:chat) do |*_args, **_kwargs|
        calls += 1
        tool_call_round('file.info', '{"path":"lib"}')
      end

      findings = SubAgent.new(job: child, instruction: 'loop forever').run

      expect(findings).to include('exceeded max tool iterations (2)')
      expect(calls).to eq(2)
    end

    # A launch kind with no entry reads the map's :default entry - so one config
    # line bounds every unlisted kind.
    it 'falls back to the :default limits entry when the kind has none (#622)' do
      fac   = factory_with(sub_agent_limits: { default: { max_iterations: 3 } })
      main  = build_launched(fac, kind: :main)
      child = build_launched(fac, requested_by: main, launch: :spawn)
      calls = 0
      allow(child.turn_engine.client).to receive(:chat) do |*_args, **_kwargs|
        calls += 1
        tool_call_round('file.info', '{"path":"lib"}')
      end

      findings = SubAgent.new(job: child, instruction: 'loop').run

      expect(findings).to include('exceeded max tool iterations (3)')
      expect(calls).to eq(3)
    end

    # An explicit keyword still beats config (the size-a-round seam stays), so a
    # caller/spec can override the configured budget.
    it 'lets an explicit max_iterations keyword win over config (#622)' do
      fac   = factory_with(sub_agent_limits: { explore: { max_iterations: 8 } })
      main  = build_launched(fac, kind: :main)
      child = build_launched(fac, requested_by: main, launch: :explore)
      allow(child.turn_engine.client).to receive(:chat) do |*_args, **_kwargs|
        tool_call_round('file.info', '{"path":"lib"}')
      end

      findings = SubAgent.new(job: child, instruction: 'loop', max_iterations: 1).run

      expect(findings).to include('exceeded max tool iterations (1)')
    end

    it 'truncates findings head+tail at its own cap (#621)' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      allow(child.turn_engine.client).to receive(:chat)
        .and_return(reply(('x' * 60) + 'MIDDLE' + ('y' * 60)))

      findings = SubAgent.new(job: child, instruction: 'be long',
                              max_findings: 40).run

      # Both ends survive and only the middle is dropped, unlike a head-only cut.
      expect(findings).to include('xxxxxxxx')
      expect(findings).to include('yyyyyyyy')
      expect(findings).not_to include('MIDDLE')
      expect(findings).to match(/truncated: \d+ chars omitted from the middle/)
    end

    # issue #619: a sub-agent's OWN tool results must pass through the same
    # output budget + spill the foreground turn uses. A read-only explore that
    # searches a big file used to push the whole raw match list onto its own
    # chain, unbounded - walking it toward the token wall the budget exists to
    # keep every agent off.
    it 'caps its own oversized tool result via the shared budget path (#619)' do
      small_output = TurnEngineFactory.new(
        registry:, locator: SessionLocator.new(workdir, session_id: SESSION_ID),
        settings: SystemSettings.from_options(
          system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536,
          output_result_bytes: 300),
        file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
        logger: Logger.new(File::NULL), system_saver: nil)
      main  = small_output.add_turn_engine_job(kind: :main, base_file_list: granted_list)
      child = small_output.add_turn_engine_job(kind: :sub_agent, requested_by: main,
                                           base_file_list: granted_list)
      chains = []
      allow(child.turn_engine.client).to receive(:chat) do |messages, **_kwargs|
        chains << messages.dup
        chains.size == 1 ? tool_call_round('file.search', '{"pattern":"needle"}') : reply('done')
      end

      File.write(File.join(workdir, 'hay.txt'),
                 (0...60).map { |i| "needle #{i} #{'y' * 40}" }.join("\n"))
      SubAgent.new(job: child, instruction: 'search for needle').run

      tool_msg = chains[1].last
      expect(tool_msg[:role]).to eq('tool')
      # The raw 60-line match list is far over 300 B: the budget capped it and
      # said so, exactly as the foreground tool path does.
      expect(tool_msg[:content]).to include('output too large')
      expect(tool_msg[:content].bytesize).to be < 60 * 50
    end

    # Every exit path delivers: a requester waiting for a value must not be
    # left waiting because the round raised.
    it 'returns an error value when the request itself fails' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      allow(child.turn_engine.client).to receive(:chat).and_raise(LLMError, 'server down')

      findings = SubAgent.new(job: child, instruction: 'read').run

      expect(findings).to start_with('error:')
      expect(findings).to include('server down')
    end

    it 'hands back partial findings when the round dies after doing tool work' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      # The first round reads a file, the request after it dies: what was already
      # read is still worth reporting to the requester.
      calls = 0
      allow(child.turn_engine.client).to receive(:chat) do |*_args, **_kwargs|
        calls += 1
        raise LLMError, 'connection reset' if calls > 1

        tool_call_round('file.info', '{"path":"lib/job.rb"}')
      end

      findings = SubAgent.new(job: child, instruction: 'inspect').run

      expect(findings).to include('partial findings')
    end

    # The count labels tool-result MESSAGES, not the character length of the
    # joined trail (the old code printed trail.length, so a real run read
    # "partial findings from 80055 tool result(s)" for 80k characters).
    it 'names the real number of tool results in partial findings (#620)' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      calls = 0
      allow(child.turn_engine.client).to receive(:chat) do |*_args, **_kwargs|
        calls += 1
        raise LLMError, 'connection reset' if calls > 3

        tool_call_round('file.info', '{"path":"lib/job.rb"}')
      end

      findings = SubAgent.new(job: child, instruction: 'inspect').run

      # Rounds 1-3 each produced one tool result, so the label says 3.
      expect(findings).to include('partial findings from 3 tool result(s)')
    end

    # issue #633: a sub-agent now runs the SHARED turn engine, so its tool calls
    # reach the log exactly like the foreground's - the bespoke loop it replaces
    # logged none of them, which is how a sub-agent's ui.dialog vanished from the
    # run log. Progress events land on this job's own queue through the same
    # Worker.emit path as every other job (the shared runner's own specs cover
    # that tagging, and it needs a live worker), so the log line is the contract
    # pinned here for a peer driven directly.
    it 'logs its tool calls like the foreground turn (issue #633)' do
      logio = StringIO.new
      fac = TurnEngineFactory.new(
        registry:, locator: SessionLocator.new(workdir, session_id: SESSION_ID),
        settings: SystemSettings.from_options(
          system_file: TurnEngine::DEFAULT_SYSTEM_PROMPT_FILE, num_ctx: 65_536),
        file_list: FileList.new([], workdir: workdir, logger: Logger.new(File::NULL)),
        logger: Logger.new(logio), system_saver: nil)
      main  = fac.add_turn_engine_job(kind: :main, base_file_list: granted_list)
      child = fac.add_turn_engine_job(kind: :sub_agent, requested_by: main,
                                  base_file_list: granted_list)
      allow(child.turn_engine.client).to receive(:chat)
        .and_return(tool_call_round('file.info', '{"path":"lib"}'), reply('done'))

      SubAgent.new(job: child, instruction: 'look').run

      expect(logio.string).to include('--- tool_calls')
      expect(logio.string).to include('calling file.info(')
    end

    # issue #657: a peer reports its own context like every other job. Its loop
    # has no TurnRunner to record usage, so the ctx cell would stay blank.
    it 'records usage into its own session so ctx shows (issue #657)' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      usage = { prompt_tokens: 1234, completion_tokens: 56, total_tokens: 1290 }
      allow(child.turn_engine.client).to receive(:chat)
        .and_return(reply('found it').merge(usage: usage))

      SubAgent.new(job: child, instruction: 'find it').run

      expect(child.turn_engine.session.context_used).to eq(tokens: 1234, estimated: false)
      # The cell is populated (not blank); no window shown because this double's
      # model_config carries no num_ctx - which ctx_of reports honestly.
      expect(AgentStats.ctx_of(child.turn_engine)).to include('1234')
    end

    # The LAST call carries the whole chain, so it must replace the earlier ones
    # rather than sum - the same rule the foreground turn follows.
    it 'takes ctx from the last call across a tool loop (issue #657)' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      calls = 0
      allow(child.turn_engine.client).to receive(:chat) do |*_args, **_kwargs|
        calls += 1
        usage = { prompt_tokens: calls == 1 ? 100 : 250 }
        body  = calls == 1 ? tool_call_round('file.info', '{"path":"lib"}') : reply('done')
        body.merge(usage: usage)
      end

      SubAgent.new(job: child, instruction: 'look').run

      expect(child.turn_engine.session.context_used).to eq(tokens: 250, estimated: false)
    end

    it 'estimates ctx when the backend reports no usage (issue #657, #677)' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      allow(child.turn_engine.client).to receive(:chat).and_return(reply('no usage'))

      SubAgent.new(job: child, instruction: 'read').run

      # #677 moved the round onto the job's own chain, so the session is no longer
      # empty after a round: a backend reporting no usage now falls back to the same
      # char estimate the foreground shows, not a blank and not a measured lie.
      expect(child.turn_engine.session.context_used).to include(estimated: true)
      expect(child.turn_engine.session.context_used[:tokens]).to be_positive
      expect(AgentStats.ctx_of(child.turn_engine)).to match(/\A\d+\z/)
    end

    it 'refuses a job with no agent' do
      job = registry.add_job(kind: :sub_agent)

      expect { SubAgent.new(job:, instruction: 'x').run }
        .to raise_error(TurnEngineError, /has no agent/)
    end
  end

  # The buffered request a sub-agent gets is NOT a sub-agent switch: streaming
  # belongs to the run's FOREGROUND job (TurnEngine#stream? -> JobRegistry#foreground),
  # because the stream's only consumer is that job's spinner tail. A peer is
  # buffered while it is a background job and streams once the user switches to it
  # (/jobs) - same job, same run posture.
  describe 'the stream posture follows the job, not the caller' do
    it 'buffers a background peer and streams it once it is the foreground job' do
      fac   = factory_with(stream: true)
      main  = build_launched(fac, kind: :main)
      child = build_launched(fac, kind: :sub_agent, requested_by: main)
      flags = []
      allow(child.turn_engine.client).to receive(:chat) do |*_args, **kwargs|
        flags << kwargs[:stream]
        reply('done')
      end

      SubAgent.new(job: child, instruction: 'look').run
      # The run switches to the peer: its NEXT request carries the stream.
      registry.foreground = child.id
      child.turn_engine.call_llm

      expect(flags).to eq([false, true])
      # The posture moved with the shown job, it did not follow the caller.
      expect(main.turn_engine.stream?).to be false
      expect(child.turn_engine.stream?).to be true
    end
  end

  # issue #677: the chain must say it belongs to a sub-agent (so it stops acting
  # as the primary agent), and a follow-up round must run over the SAME chain so
  # the peer does not forget its own first answer.
  describe 'its identity and one chain (issue #677)' do
    it 'carries a sub-agent identity block in the single system message' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      prompt = child.turn_engine.session.system_prompt

      expect(prompt).to include('You Are a Sub-Agent')
      expect(prompt).to include("job ##{child.id}")
      expect(prompt).to include("started by job ##{main.id}")
      expect(prompt).to include('not the primary agent')
      # The base prompt tells the foreground to use ui.notify; the block corrects
      # that for a peer that has no such tool, and defuses the empty agent.list
      # trap (no peers of your own, not "you are top level").
      expect(prompt).to include('do not have the ui.notify tool')
      expect(prompt).to include('does NOT mean you are the top-level agent')
      # A depth-1 peer sits under the cap, so it may still start its own peers.
      expect(prompt).to include('may start your own sub-agent peers')
      # The chain shape is unchanged: identity rides the one system message.
      expect(child.turn_engine.session.chain.first.role).to eq('system')
    end

    # The whole point of the one-chain fix: round 1 lands on the job's own session,
    # so a later round over that session already carries the first answer.
    it 'runs round 1 on the job chain so a follow-up round sees it' do
      main  = build_job(kind: :main)
      child = build_job(requested_by: main)
      allow(child.turn_engine.client).to receive(:chat)
        .and_return(tool_call_round('file.info', '{"path":"lib"}'), reply('the answer'))

      SubAgent.new(job: child, instruction: 'find it').run

      chain = child.turn_engine.session.chain
      expect(chain.map(&:role)).to eq(%w[system user assistant tool assistant])
      contents = chain.map(&:content)
      expect(contents).to include('find it')
      expect(contents).to include('the answer')

      # A follow-up (the relay round answers over this same session): what the peer
      # next sends already holds round 1's instruction and its own answer.
      sent = nil
      allow(child.turn_engine.client).to receive(:chat) do |messages, **_kwargs|
        sent = messages
        reply('round 2 sees it')
      end
      child.turn_engine.session.add_user('follow up please')
      # The wire boundary: a turn sends the chain's HASHES, not its Messages.
      child.turn_engine.client.chat(child.turn_engine.session.chain.to_h_array, tools: nil, stream: false)
      expect(sent.map { |m| m[:content] }).to include('the answer')
    end
  end
end
