# frozen_string_literal: true

require 'spec_helper'
require 'logger'
require 'stringio'
require 'param_overrides'
require 'model_config'
require 'ui/spinner'
require 'output_buffer'
require 'session_manager'
require 'system_settings'
require 'job_registry'
require 'system_saver'
require 'fileutils'
require 'tmpdir'
require 'result_spill'
require 'compact_archive'

# The id a spec hands the run-owner save path. Session carries no id (the id is
# the session directory name), so a spec naming one names it here.
SESSION_ID = 'aaaaaaaa-0000-0000-0000-000000000000'

# Regression coverage for issue #64: auto-compact must run BEFORE the LLM
# call (at the start of the next prompt), never after the response, where it
# would race with a pending dialog (ui.dialog / grant prompt) for stdin and
# swallow the user's answer as a cancel.
RSpec.describe SessionManager do
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:file_list) { FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL)) }
  let(:logger) { Logger.new(File::NULL) }

  # A worker always runs on a registry + job (#286); an un-started one is
  # enough to capture Worker.emit events. Build the smallest real registry.
  def emit_task
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    job = registry.add_job(kind: :main)
    Worker.new(registry:, job:, logger: Logger.new(File::NULL))
  end

  # A minimal stand-in for Harness providing only what SessionManager uses.
  # NOTE: in the post-refactor design the harness no longer owns a spinner
  # or an output buffer - the buffer belongs to the JOB (lib/job.rb) and the
  # spinner to MainLoop (lib/main_loop.rb). SessionManager emits typed events onto the worker's outbox
  # (the single event queue) via `Worker.emit`. Specs that assert on emitted
  # entries set `Thread.current[:harness_worker]` to a worker instance and drain
  # its outbox; specs that drive the real drain loop go through MainLoop.
  let(:harness) do
    Class.new do
      attr_accessor :session, :locator, :client, :history, :file_list, :session_manager

      # #286: the postures SessionManager#save_session reads live on the
      # harness' SystemSettings, so this stub's accessors forward to @settings
      # (a test writes harness.yolo = and the save sees it on the settings).
      def yolo=(val); settings.yolo = val; end
      def yolo? = settings.yolo?
      def stream=(val); settings.stream = val; end
      def stream? = settings.stream?
      def markdown=(val); settings.markdown = val; end
      def markdown? = settings.markdown?
      # issue #405: save_session records what MCP servers connected, so the
      # stub mirrors Harness#mcp_connected_summary (settable so a spec can put a
      # connected summary in place of the empty default).
      attr_writer :mcp_connected_summary
      def mcp_connected_summary = @mcp_connected_summary || []
      # issue #359: build_user_prompt states the planning expectation when the
      # mode is on, so the stub mirrors Harness#plan? / plan=.
      attr_writer :plan
      def plan?; @plan == true; end

      def initialize(session, client)
        @session = session
        @locator = SessionLocator.new(Dir.pwd, session_id: SESSION_ID)
        @client  = client
        @history = nil
        @logger  = Logger.new(File::NULL)
        @settings = SystemSettings.from_options(
          { num_ctx: 65_536, auto_save: false })
        @model_config = ModelConfig.new({ num_ctx: 65_536, auto_save: false })
        @file_list = FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL))
      end

      attr_accessor :settings, :model_config, :logger

      def compact_recent_messages
        SystemSettings::DEFAULT_COMPACT_RECENT_MESSAGES
      end

      def compact_auto_threshold
        SystemSettings::DEFAULT_COMPACT_AUTO_THRESHOLD
      end

      # issue #151: default reserved headroom (the stub mirrors Harness).
      def compact_reserved_tokens
        SystemSettings::DEFAULT_COMPACT_RESERVED_TOKENS
      end

      def compact_trigger_tokens
        @session.compact_trigger(model_config.num_ctx, compact_auto_threshold,
                                 reserved_tokens: compact_reserved_tokens)
      end

      def compact_max_size
        SystemSettings::DEFAULT_COMPACT_MAX_SIZE
      end

      # Mirrors Harness#tools_payload: the summary call sends the SAME tool
      # definitions the live turn sends (#246; doc/compaction_cache_design.md).
      def tools_payload
        [{ type: 'function', function: { name: 'test.echo', id: 'test.echo' } }]
      end

      # Delegates to the (stubbed) client so the spec can record call order.
      # The kwargs mirror Harness#call_llm's per-turn overrides (a sub-agent's
      # iteration bound and stream posture); these specs never set them.
      def call_llm(**)
        data = @client.chat(@session.chain.to_a)
        { reasoning: nil, content: 'ok', stats: {} }
      end

      def emit_stats(_stats)
        # no-op in specs
      end

      # Mirrors Harness#context_indicator (the real one formats the same).
      def context_indicator
        used = @session.context_used
        return nil if used.nil?

        "🧠 ctx #{used[:estimated] ? '~' : ''}#{used[:tokens]}/#{model_config.num_ctx} (0%)"
      end

      # Mirrors Harness#context_indicator_live (issue #126, compact form per
      # issue #271): estimates the current chain. The spinner calls this every
      # frame, so it must exist.
      def context_indicator_live(_messages = nil)
        '🧠 ~0% (66K)'
      end

      # Mirrors Harness#request_wait_suffix (issue #28): the spinner's suffix
      # is a callable the harness owns, because a streaming turn swaps it for
      # the live tail of the answer.
      def request_wait_suffix
        -> { context_indicator_live }
      end

      # issue #430: stub mirrors Harness#report_discarded_note (run_prompt
      # calls it for each submit the previous turn left held).
      attr_reader :discarded_notes

      def report_discarded_note(note)
        return nil if note.nil?

        (@discarded_notes ||= []) << note
        note
      end

      # Mirrors Harness#report_unread_peer_message: a peer's message the job
      # never got a turn to read is NOT a user note the user should resend.
      attr_reader :unread_peer_messages

      def report_unread_peer_message(text)
        return nil if text.nil?

        (@unread_peer_messages ||= []) << text
        text
      end
    end.new(session, client)
  end

  let(:backend) { double('backend', api_type: :openai, endpoint_path: '/chat/completions') }
  let(:client) { double('client', chat: nil, backend: backend) }
  let(:manager) { described_class.new(harness, file_list, logger: Logger.new(File::NULL)) }

  # issue #217: the UI (/model, /models, startup banner) shows WHERE a call
  # goes via target_display - api type + endpoint path. This harness's stub
  # client has a backend because the spinner line names its api type (see the
  # #request_spinner_detail specs).
  describe '#target_display' do
    it 'shows the openai target' do
      expect(backend).to receive(:api_type).and_return(:openai)
      expect(backend).to receive(:endpoint_path).and_return('/chat/completions')

      expect(manager.target_display).to eq('openai /chat/completions')
    end

    it 'shows the ollama target' do
      allow(backend).to receive(:api_type).and_return(:ollama)
      allow(backend).to receive(:endpoint_path).and_return('/api/chat')

      expect(manager.target_display).to eq('ollama /api/chat')
    end
  end

  # Issue #283: the spinner line of an LLM request is one method with ONE
  # caller (Harness#call_llm, once per request). send_session no longer emits
  # it, so nothing can hold a stale message for the rest of a turn.
  describe '#request_spinner_detail (issue #283)' do
    def emitted_details
      task = emit_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      begin
        manager.request_spinner_detail
        events = []
        loop do
          m = task.poll(0)
          break unless m
          events << m
        end
        events
      ensure
        Thread.current[:harness_worker] = old_current
      end
    end

    # Issue #271 compacted the line: the who sits in parentheses after the
    # verb and only the API TYPE is named (the endpoint path stays in
    # target_display for /model, /models and the startup banner).
    # The who is the profile's DISPLAY name (ModelConfig#active_profile_name);
    # the id is the selection key and never reaches the spinner line.
    it 'emits exactly one spinner_detail with the model and the api type' do
      harness.model_config.active_profile_id = 'local'
      harness.model_config.active_profile_name = 'qwen2.5-coder:32b'

      events = emitted_details

      expect(events.map { |e| e[:type] }).to eq([:spinner_detail])
      expect(events.first[:origin]).to eq(:session_manager)
      expect(events.first[:content][:message])
        .to eq('Sending (qwen2.5-coder:32b / openai)')
      expect(events.first[:content][:suffix]).to respond_to(:call)
    end

    it 'names the api type only when the client reports a backend' do
      harness.model_config.active_profile_id = 'raw-model'
      harness.model_config.active_profile_name = 'raw-model'
      harness.client = Class.new { def chat(*) = nil; }.new

      expect(emitted_details.first[:content][:message]).to eq('Sending (raw-model)')
    end

    it 'still emits a bare Sending line when no model is configured' do
      harness.model_config.active_profile_id = nil

      expect(emitted_details.first[:content][:message])
        .to eq('Sending (openai)')
    end
  end

  # Simulate a session whose last response already used past the threshold.
  def make_session_over_threshold
    session.add_user('hello')
    session.add_assistant('hi there')
    session.add_user('more work')
    session.add_assistant('done with more work')
    session.record_stats(usage: { prompt_tokens: 60_000, total_tokens: 61_000 })
  end

  describe 'auto-compact ordering (issue #64)' do
    it 'compacts BEFORE the LLM call when the threshold is exceeded' do
      make_session_over_threshold
      order = []

      allow(manager).to receive(:compact_session) { order << :compact; { before: 5, after: 3 } }
      allow(client).to receive(:chat) { order << :llm_call }

      manager.run_prompt('next instruction')

      expect(order).to eq(%i[compact llm_call])
    end

    it 'never compacts AFTER the response (no race with a pending dialog)' do
      make_session_over_threshold
      order = []

      allow(manager).to receive(:compact_session) { order << :compact; { before: 5, after: 3 } }
      allow(client).to receive(:chat) { order << :llm_call }

      manager.run_prompt('next instruction')

      compact_idx = order.index(:compact)
      llm_idx     = order.index(:llm_call)
      expect(compact_idx).not_to be_nil
      expect(llm_idx).not_to be_nil
      expect(compact_idx).to be < llm_idx, 'auto-compact must run before the LLM call, not after'
    end

    it 'does not compact when the threshold is not exceeded' do
      session.add_user('hello')
      session.add_assistant('hi there')
      session.record_stats(usage: { prompt_tokens: 1_000, total_tokens: 1_500 })

      expect(client).to receive(:chat)
      expect(manager).not_to receive(:compact_session)

      manager.run_prompt('next instruction')
    end

    it 'still sends the prompt when auto-compact fails (best-effort)' do
      make_session_over_threshold
      allow(manager).to receive(:compact_session) { raise HarnessError, 'boom' }
      allow(client).to receive(:chat)

      expect { manager.run_prompt('next instruction') }.not_to raise_error
      expect(client).to have_received(:chat)
    end
  end

  # issue #430: a note is scoped to the turn it was typed in. When a turn ends
  # or dies with one still pending, the next send must drop it (with an honest
  # line) instead of injecting it as a phantom mid-turn note into a new prompt.
  describe 'a note left over from an earlier turn (issue #430)' do
    it 'is dropped at the start of the send, not injected into the new prompt' do
      held = JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :main)
      held.submit('stale steering')
      manager.owner_job = held
      allow(client).to receive(:chat)

      manager.run_prompt('next instruction')

      expect(harness.discarded_notes).to eq(['stale steering'])
      expect(held.take_held_notes).to be_empty
    end

    # A peer's message is not the user's line: the honest line says what was
    # missed, and never tells the user to resend something they never typed.
    it 'reports an unread peer message as a peer message, not as a discarded note' do
      held = JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :main)
      held.deliver('4 * 8 = 32', from: 7)
      manager.owner_job = held
      allow(client).to receive(:chat)

      manager.run_prompt('next instruction')

      expect(harness.unread_peer_messages).to eq(
        ["#{Job::PEER_MESSAGE_PREFIX} (job #7): 4 * 8 = 32"])
      expect(harness.discarded_notes).to be_nil
    end
  end

  # The idle half of the claim point (issue #286): a peer answered while no turn
  # of this job was live, so its message gets a turn of its own. There is no
  # user prompt - the peer's message IS the input.
  describe '#run_peer_messages (a peer message gets a turn of its own)' do
    it 'puts the message in the chain as a user message and sends it' do
      held = JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :main)
      held.deliver('4 * 8 = 32', from: 7)
      manager.owner_job = held
      allow(client).to receive(:chat)

      manager.run_peer_messages

      # The peer message is its own faithful user entry (no instruction spliced
      # into it); the framing is a separate entry that trails it.
      relay = session.chain[-2].content
      expect(relay).to eq("#{Job::PEER_MESSAGE_PREFIX} (job #7): 4 * 8 = 32")
      # The trailing entry carries only the directive (the header already says
      # who the message is from), so it re-labels nothing.
      expect(session.chain.last.content).to include("Reply in full to")
      expect(client).to have_received(:chat)
      expect(held.pending_peer_deliveries).to eq(0)
    end

    # The e63caae8 relay returned a lazy 2-token stub ("From") and stopped: a
    # bare peer line at the tail of a long tool trail gives a small model
    # nothing framing the ask. The relay turn states its job so the answer
    # arrives whole, not as a fragment the user must continue. The framing is
    # the LAST entry, so it is the freshest thing the model reads.
    it 'frames the message with the relay instruction so the answer comes whole' do
      held = JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :main)
      held.deliver('the finding', from: 7)
      manager.owner_job = held
      allow(client).to receive(:chat)

      manager.run_peer_messages

      expect(session.chain[-2].content)
        .to eq("#{Job::PEER_MESSAGE_PREFIX} (job #7): the finding")
      framing = session.chain.last.content
      expect(framing).to include("Reply in full to the agent message just above")
      expect(framing).to include("Do not answer with a fragment")
    end

    # Several peers can answer while a job idles (agent.spawn ping-pong,
    # issue #612's open question): each keeps its own faithful entry, and the
    # framing is stated ONCE at the end rather than repeated inline in each.
    it 'keeps each message its own entry and frames a multi-message relay once' do
      held = JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :main)
      held.deliver('finding one', from: 7)
      held.deliver('finding two', from: 8)
      manager.owner_job = held
      allow(client).to receive(:chat)

      manager.run_peer_messages

      contents = session.chain.map(&:content)
      expect(contents).to include(
        "#{Job::PEER_MESSAGE_PREFIX} (job #7): finding one",
        "#{Job::PEER_MESSAGE_PREFIX} (job #8): finding two")
      # One directive for the whole batch, phrased for the plural.
      framing = session.chain.last.content
      expect(framing).to include("Reply in full to the agent messages just above")
      # Framing appears exactly once, not once per message.
      expect(contents.count { |c| c.include?("Do not answer with a fragment") }).to eq(1)
    end

    it 'sends nothing when no peer message is held' do
      manager.owner_job = JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :main)
      allow(client).to receive(:chat)

      expect(manager.run_peer_messages).to be_nil
      expect(client).not_to have_received(:chat)
    end
  end

  describe 'resulting context size after compaction (issue #70)' do
    it 'reports the estimated context size after compaction' do
      session.add_user('hello')
      session.add_assistant('hi there')

      line = harness.context_indicator

      expect(line).to match(/\A🧠 ctx ~\d+\/65536 \(\d+%\)\z/)
    end

    it 'is nil when there is nothing to measure' do
      expect(harness.context_indicator).to be_nil
    end

    it 'is included in the compact_session result hash' do
      4.times { |i| session.add_user("msg #{i}"); session.add_assistant("reply #{i}") }
      allow(client).to receive(:chat) do
        { choices: [{ message: { content: 'summary text' } }] }
      end

      result = manager.compact_session
      expect(result[:context_line]).to match(/🧠 ctx ~\d+\/65536 \(\d+%\)/)
    end

  end

  # The system.json a save writes - and every SYSTEM key in it (postures,
  # palette, mcp, the job map) - is produced by the run owner's save_run over
  # the registry AND the settings its saver was built with, never by a job
  # SessionManager.
  # save_system wires this harness as job #0 and drives that single write.
  def read_system_json(id)
    JSON.parse(File.read(SessionLocator.new(Dir.pwd, session_id: id).system_file_path))
  end

  def save_system(manager, file_list, registry = nil)
    registry ||= JobRegistry.new(logger: Logger.new(File::NULL))
    job = registry.add_job(kind: :main, harness: harness)
    registry.foreground = job.id
    harness.file_list = file_list
    harness.session_manager = manager
    SystemSaver.new(SessionLocator.new(Dir.pwd, session_id: SESSION_ID), registry, settings: harness.settings, logger: Logger.new(File::NULL)).save_run
  end

  describe 'auto-save at prompt boundaries (issue #107)' do
    # Each spec builds its own manager bound to a tmp workdir so the auto-
    # save writes land in an isolated .harness/sessions/ and never in the
    # real project state.
    def with_tmp_manager(auto_save: true)
      Dir.mktmpdir do |dir|
        file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
        manager   = described_class.new(harness, file_list, logger: Logger.new(File::NULL))
        harness.settings = SystemSettings.from_options({ num_ctx: 65_536, auto_save: auto_save })
        yield manager, file_list, dir
      end
    end

    it 'does not save when auto_save is disabled' do
      with_tmp_manager(auto_save: false) do |manager, _, _|
        session.add_user('hello')
        expect(manager).not_to receive(:save_session)
        manager.maybe_auto_save('test')
      end
    end

    it 'does not save when the session is still empty' do
      with_tmp_manager do |manager, _, _|
        expect(manager).not_to receive(:save_session)
        manager.maybe_auto_save('test')
      end
    end

    it 'persists the session when auto_save is on and there is content' do
      with_tmp_manager do |manager, _, _|
        session.add_user('hello')
        # Auto-save writes only this job's own conversation file (issue #548),
        # under the harness locator's workdir (Dir.pwd), not the tmp dir.
        path = SessionLocator.new(Dir.pwd, session_id: SESSION_ID).job_session_file_path(0)
        FileUtils.rm_f(path)
        expect(manager).to receive(:save_session).and_call_original
        expect { manager.maybe_auto_save('test') }.to change { File.file?(path) }.from(false).to(true)
      end
    end

    it 'de-duplicates saves within AUTOSAVE_MIN_INTERVAL' do
      with_tmp_manager do |manager, _, _|
        session.add_user('hello')
        expect(manager).to receive(:save_session).once.and_call_original
        manager.maybe_auto_save('first')
        manager.maybe_auto_save('second')
      end
    end

    it 'warns and continues when the save fails' do
      with_tmp_manager do |manager, _, _|
        session.add_user('hello')
        allow(manager).to receive(:save_session)
          .and_raise(Errno::EACCES, 'read-only file system')
        expect { manager.maybe_auto_save('test') }.not_to raise_error
      end
    end

  end

  # issue #207: the session JSON lives INSIDE the session's own directory
  # (.harness/sessions/<id>/session.json), alongside its log and history -
  # not as <id>.json next to the per-session dirs.
  describe 'session JSON in the session dir (issue #207)' do
    let(:sid) { 'f7931611-30b4-4b4b-aec6-f7083ef2942a' }

    def seed_saved_session(dir)
      sessions = File.join(dir, '.harness/sessions', sid)
      FileUtils.mkdir_p(sessions)
      saved = session.to_h(file_list)
      saved[:session_id] = sid
      File.write(File.join(sessions, 'session.json'), JSON.generate(saved))
      sessions
    end

    it '#session_file_path points inside the session dir' do
      Dir.mktmpdir do |dir|
        file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
        manager   = described_class.new(harness, file_list, logger: Logger.new(File::NULL))

        expect(manager.session_file_path)
          .to eq(File.join(Dir.pwd, '.harness/sessions', SESSION_ID, 'system.json'))
      end
    end

    it '#save_session writes into the session dir (no stray <id>.json)' do
      Dir.mktmpdir do |dir|
        file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
        manager   = described_class.new(harness, file_list, logger: Logger.new(File::NULL))
        session.add_user('hello')

        expect(save_system(manager, file_list)).to eq(SESSION_ID)

        path = manager.session_file_path
        expect(File.file?(path)).to be true
        # The old layout's file must NOT appear next to the session dirs.
        expect(File.exist?(File.join(dir, '.harness/sessions', "{SESSION_ID}.json")))
          .to be false
      end
    end
  end
  # issue #221: the YOLO consent posture travels with the session save
  # (like active_profile_id / param_overrides - it is harness state, not
  # conversation state) and is written as a plain boolean, so a session saved
  # before the feature has no key. The RESUME side of the round trip is
  # Harness#apply_resume_state, covered in spec/lib/harness/harness_initialize_spec.rb.
  describe 'YOLO posture round trip (issue #221)' do
    def save_with_yolo(dir, on)
      file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
      manager   = described_class.new(harness, file_list, logger: Logger.new(File::NULL))
      harness.yolo = on
      session.add_user('hello')
      save_system(manager, file_list)
      read_system_json(SESSION_ID)
    end

    it 'saves the posture as a plain boolean' do
      Dir.mktmpdir do |dir|
        data = save_with_yolo(dir, true)
        expect(data['yolo']).to be(true)

        data = save_with_yolo(dir, false)
        expect(data['yolo']).to be(false)
      end
    end
  end

  # issue #303: the palette the user picked for this session travels with the
  # save too (same treatment as the posture). Stored as its NAME, not as a
  # color table, so the resume side can validate it against the palettes this
  # build has. RESUME side: Harness#apply_resume_state, in harness_initialize_spec.rb.
  describe 'output palette round trip (issue #303)' do
    it 'saves the palette name' do
      Dir.mktmpdir do |dir|
        file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
        manager   = described_class.new(harness, file_list, logger: Logger.new(File::NULL))
        session.add_user('hello')
        save_system(manager, file_list)
        data = read_system_json(SESSION_ID)

        expect(data['output_palette']).to eq('default')
      end
    end
  end

  # issue #405: the MCP servers THIS run connected travel with the session, so a
  # resumed run can compare them with its own config and say what the saved
  # conversation could call. Stored per connected server (a down server
  # contributed no tools, so it is not part of what the conversation had).
  # RESUME side (#687: the run owner reports once, CLI#setup ->
  # Mcp::Manager#report_saved_session) is tested in cli_spec.rb and
  # manager_spec.rb.
  describe 'MCP connected servers round trip (issue #405)' do
    def save_with_mcp(dir, summary)
      file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
      manager   = described_class.new(harness, file_list, logger: Logger.new(File::NULL))
      harness.mcp_connected_summary = summary
      session.add_user('hello')
      save_system(manager, file_list)
      read_system_json(SESSION_ID)
    end

    it 'saves each connected server with the tool names it contributed' do
      summary = [{ name: 'fs', transport: 'stdio', tools: ['fs.read_file'] }]
      Dir.mktmpdir do |dir|
        # The read-back is plain JSON.parse (string keys); the resume side parses
        # with symbolize_names and report_saved_session normalizes either shape.
        expect(save_with_mcp(dir, summary)['mcp_connected'])
          .to eq([{ 'name' => 'fs', 'transport' => 'stdio', 'tools' => ['fs.read_file'] }])
      end
    end

    it 'saves an empty list when no MCP server connected (no MCP code ran)' do
      Dir.mktmpdir do |dir|
        expect(save_with_mcp(dir, [])['mcp_connected']).to eq([])
      end
    end
  end

  # issue #458: the run OutputBuffer tail (what the user SAW - their prompts as
  # :user entries plus the model/tool side) travels with the session so a resumed
  # run can redraw it. It is written only when the manager has an injected
  # registry (a run-side record, like mcp_connected), and a SessionManager
  # built without one must not break the save.
  describe 'resume replay tail round trip (issue #458)' do
    def save_with_replay(dir, tail)
      harness_double = Class.new do
        attr_reader :settings, :model_config, :logger, :session, :locator
        attr_accessor :file_list, :session_manager
        def initialize(session)
          @session = session
          @locator = SessionLocator.new(Dir.pwd, session_id: SESSION_ID)
          @logger  = Logger.new(File::NULL)
          @settings = SystemSettings.from_options({ auto_save: false })
          @model_config = ModelConfig.new({ num_ctx: 65_536 })
        end
        def output_palette = UI::Palette.fetch(nil)
        def mcp_connected_summary = []
        def yolo? = false
        def stream? = false
        def markdown? = false
      end.new(session)
      fl = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
      manager = described_class.new(harness_double, fl, logger: Logger.new(File::NULL))
      registry = JobRegistry.new(logger: Logger.new(File::NULL))
      job = registry.add_job(kind: :main, harness: harness_double)
      harness_double.file_list = fl
      harness_double.session_manager = manager
      registry.foreground_buffer.restore(tail)
      session.add_user('hello')
      SystemSaver.new(SessionLocator.new(Dir.pwd, session_id: SESSION_ID), registry, settings: harness.settings, logger: Logger.new(File::NULL)).save_run
      JSON.parse(File.read(File.join(Dir.pwd, '.harness', 'sessions', SESSION_ID,
                                     'jobs', '0', 'replay.json')), symbolize_names: true)
    end

    it 'writes the saved tail as a replay_tail array' do
      tail = [{ type: :user, origin: :user, content: 'fix the parser' },
              { type: :response, origin: :session_manager, content: 'done' }]
      Dir.mktmpdir do |dir|
        data = save_with_replay(dir, tail)
        # JSON round trip keeps the keys symbol (symbolize_names) but the
        # type/origin values come back as strings; the registry re-symbols them
        # on a resumed run.
        expect(data).to eq(
          tail.map { |e| e.merge(type: e[:type].to_s, origin: e[:origin].to_s) }
        )
      end
    end
  end

  # issue #548 increment 4b: a job saves to its OWN jobs/<id>/ dir (so a
  # sub-agent harness no longer writes into the foreground dir), and a per-job
  # save keys on the RUN id (a sub-agent's own session uuid must not mint a
  # stray top-level session dir).
  describe 'per-job session save (issue #548 increment 4b)' do
    it 'writes the job OWN dir when job_id is not the foreground' do
      Dir.mktmpdir do |dir|
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        registry.add_job(kind: :main)
        registry.add_job(kind: :sub_agent)
        file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
        mgr = described_class.new(harness, file_list, logger: Logger.new(File::NULL))
        mgr.job_id = 1 # this manager is the sub-agent job
        session.add_user('sub-agent work')

        mgr.save_session

        job1 = File.join(Dir.pwd, '.harness', 'sessions', SESSION_ID,
                         'jobs', '1', 'session.json')
        expect(File.file?(job1)).to be(true)
        # #650: the chain is its own file beside the metadata; session.json holds
        # none of it.
        chain = File.join(Dir.pwd, '.harness', 'sessions', SESSION_ID,
                          'jobs', '1', 'messages.json')
        expect(File.file?(chain)).to be(true)
        expect(JSON.parse(File.read(chain), symbolize_names: true)
          .map { |m| m[:content] }).to include('sub-agent work')
        meta = JSON.parse(File.read(job1), symbolize_names: true)
        expect(meta).not_to have_key(:messages)
      end
    end

    it 'save_job_session writes under the locator session id' do
      Dir.mktmpdir do |dir|
        file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
        mgr = described_class.new(harness, file_list, logger: Logger.new(File::NULL))
        mgr.job_id = 2
        session.add_user('chain')

        mgr.save_job_session

        path = File.join(Dir.pwd, '.harness', 'sessions', SESSION_ID, 'jobs', '2', 'session.json')
        expect(File.file?(path)).to be(true)
      end
    end
  end

  # issue #766: the heartbeat asks every interval, so a save that finds the files
  # already on disk must WRITE NOTHING and answer false - the callers log a save
  # only on a real write. The comparison is with DISK bytes, so a file deleted or
  # edited behind the run's back is rewritten by the next save.
  describe 'an unchanged save writes nothing (issue #766)' do
    # An isolated locator per example: the save must never touch the real
    # project state, and job 77 is nobody else's id.
    def tmp_job_manager
      Dir.mktmpdir do |dir|
        harness.locator = SessionLocator.new(dir, session_id: SESSION_ID)
        file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
        mgr = described_class.new(harness, file_list, logger: Logger.new(File::NULL))
        mgr.job_id = 77
        yield mgr, dir
      end
    end

    def job_files(dir)
      locator = SessionLocator.new(dir, session_id: SESSION_ID)
      [locator.job_messages_file_path(77), locator.job_session_file_path(77)]
    end

    it 'a first save writes both files and answers true' do
      tmp_job_manager do |mgr, dir|
        session.add_user('hello')

        expect(mgr.save_job_session).to be(true)
        job_files(dir).each { |path| expect(File.file?(path)).to be(true) }
      end
    end

    it 'a second identical save answers false and rewrites nothing' do
      tmp_job_manager do |mgr, dir|
        session.add_user('hello')
        mgr.save_job_session
        before = job_files(dir).to_h { |path| [path, File.binread(path)] }

        expect(mgr.save_job_session).to be(false)
        job_files(dir).each { |path| expect(File.binread(path)).to eq(before[path]) }
      end
    end

    it 'a save after the chain changed answers true and writes the new chain' do
      tmp_job_manager do |mgr, dir|
        session.add_user('hello')
        mgr.save_job_session

        session.add_user('more work')

        expect(mgr.save_job_session).to be(true)
        chain = JSON.parse(File.read(job_files(dir).first), symbolize_names: true)
        expect(chain.map { |m| m[:content] }).to include('more work')
      end
    end

    # A chain with non-ASCII content (accents, arrows, emoji - routine in tool
    # output and model answers) is what the byte comparison must not get wrong:
    # binread is ASCII-8BIT and == against a UTF-8 string is false for
    # non-ASCII content even when the bytes on disk are identical.
    it 'dedupes non-ASCII content (byte comparison, not cross-encoding)' do
      tmp_job_manager do |mgr, _dir|
        session.add_user('résumé → ready ✓')

        expect(mgr.save_job_session).to be(true)
        expect(mgr.save_job_session).to be(false)
      end
    end

    it 'rewrites a file deleted behind the run (disk, not an in-memory digest)' do
      tmp_job_manager do |mgr, dir|
        session.add_user('hello')
        mgr.save_job_session
        FileUtils.rm_f(job_files(dir).first)

        expect(mgr.save_job_session).to be(true)
        expect(File.file?(job_files(dir).first)).to be(true)
      end
    end
  end

  # issue #822: the same two job files can be written by TWO threads - the run
  # owner's save (SystemSaver#save_run, Job#save_finished_chain, exit, /save)
  # and the job's own worker (:save ask, auto-save) - and the turn_live? guard
  # between them is a sample, not a claim. The per-job save lock makes each
  # save's read+write ONE critical section, so the writers can neither tear a
  # file nor land a stale snapshot after a newer one.
  describe 'the save lock serializes the two writers (issue #822)' do
    # Both halves of a save are instrumented - the chain read (to_h) and the
    # file write (write_own_job_session) - and nothing real is written. The
    # recorded order pins that ONE thread's read+write completes before the
    # other's begins: the whole save is the critical section, not just the
    # write (a lock only around the write would still let a stale snapshot
    # land last).
    it "one thread's read+write completes before the other's begins" do
      order = []
      allow(session).to receive(:to_h) do |*|
        order << [Thread.current[:tag], :read]
        sleep 0.05
        order << [Thread.current[:tag], :read_done]
        {}
      end
      allow(manager).to receive(:write_own_job_session) do |_chain_h|
        order << [Thread.current[:tag], :write]
        sleep 0.05
        order << [Thread.current[:tag], :write_done]
        true
      end

      first = Thread.new do
        Thread.current[:tag] = :first
        manager.save_job_session
      end
      sleep 0.01
      second = Thread.new do
        Thread.current[:tag] = :second
        manager.save_job_session
      end
      first.join
      second.join

      expect(order).to eq(
        [[:first, :read], [:first, :read_done], [:first, :write], [:first, :write_done],
         [:second, :read], [:second, :read_done], [:second, :write], [:second, :write_done]]
      )
    end
  end

  # issue #286: the foreground job travels with the session as an ID (harness
  # state, like the postures). The save side is guarded by respond_to? so a
  # harness double with no injected registry still saves; the RESUME side is
  # CLI#setup, covered in cli_spec.rb.
  describe 'foreground job round trip (issue #286)' do
    def save_with_registry(dir, registry)
      # A local for the session: a singleton block is instance_exec'd on the
      # double, so naming `session` inside it would recurse forever.
      sess = session
      double = Object.new
      double.define_singleton_method(:session) { sess }
      double.define_singleton_method(:settings) { harness.settings }
      double.singleton_class.attr_accessor :file_list, :session_manager
      double.define_singleton_method(:settings) { SystemSettings.from_options({ auto_save: false }) }
      double.define_singleton_method(:model_config) { ModelConfig.new({}) }
      double.define_singleton_method(:logger) { Logger.new(File::NULL) }
      double.define_singleton_method(:locator) do
        SessionLocator.new(Dir.pwd, session_id: SESSION_ID)
      end
      double.define_singleton_method(:output_palette) { UI::Palette.fetch(nil) }
      double.define_singleton_method(:mcp_connected_summary) { [] }
      double.define_singleton_method(:yolo?) { false }
      double.define_singleton_method(:stream?) { false }
      double.define_singleton_method(:markdown?) { false }

      fl = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
      manager = described_class.new(double, fl, logger: Logger.new(File::NULL))
      double.file_list = fl
      double.session_manager = manager
      # The manager is on the harness BEFORE the attach: Job#attach_harness wires
      # the manager to its job, exactly as the factory does for a real one.
      registry.foreground_job.attach_harness(double)
      SystemSaver.new(SessionLocator.new(Dir.pwd, session_id: SESSION_ID), registry, settings: harness.settings, logger: Logger.new(File::NULL)).save_run
      JSON.parse(File.read(File.join(Dir.pwd, '.harness', 'sessions', SESSION_ID,
                                     'system.json')), symbolize_names: true)
    end

    it 'writes the foreground as the retained job id' do
      Dir.mktmpdir do |dir|
        registry = JobRegistry.new(logger: Logger.new(File::NULL))
        registry.add_job(kind: :main)
        node = registry.add_job(kind: :command, requested_by: registry.jobs.first)
        registry.foreground = node.id

        expect(save_with_registry(dir, registry)[:foreground_job]).to eq(node.id)
      end
    end
  end

  # issue #28: the streaming posture travels with the session save too (same
  # treatment as yolo - harness posture, not conversation state), as a plain
  # boolean so a session saved before the feature simply has no key. The
  # RESUME side is Harness#apply_resume_state, covered in harness_initialize_spec.rb.
  describe 'streaming posture round trip (issue #28)' do
    def save_with_stream(dir, on)
      file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
      manager   = described_class.new(harness, file_list, logger: Logger.new(File::NULL))
      harness.stream = on
      session.add_user('hello')
      save_system(manager, file_list)
      read_system_json(SESSION_ID)
    end

    it 'saves the posture as a plain boolean' do
      Dir.mktmpdir do |dir|
        expect(save_with_stream(dir, true)['stream']).to be(true)
        expect(save_with_stream(dir, false)['stream']).to be(false)
      end
    end
  end
  # issue #106: the markdown rendering posture travels with the session save too
  # (a harness posture, like stream), as a plain boolean so a session saved
  # before the feature simply has no key. RESUME side: Harness#apply_resume_state.
  describe 'markdown posture round trip (issue #106)' do
    def save_with_markdown(dir, on)
      file_list = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
      manager   = described_class.new(harness, file_list, logger: Logger.new(File::NULL))
      harness.markdown = on
      session.add_user('hello')
      save_system(manager, file_list)
      read_system_json(SESSION_ID)
    end

    it 'saves the posture as a plain boolean' do
      Dir.mktmpdir do |dir|
        expect(save_with_markdown(dir, true)['markdown']).to be(true)
        expect(save_with_markdown(dir, false)['markdown']).to be(false)
      end
    end
  end

  # issue #359: the planning mode's whole value is that the MODEL knows the mode
  # is on and holds back from editing. build_user_prompt states the expectation
  # every turn while the mode is on, and says nothing when it is off.
  describe 'planning mode advisory channel (issue #359)' do
    it 'states the planning expectation in the prompt when the mode is on' do
      harness.plan = true
      prompt = manager.build_user_prompt('fix the bug')

      expect(prompt).to include('## Planning mode (advisory)')
      expect(prompt).to include('Planning mode is ON')
      expect(prompt).to include('Do not rush to edit files')
      # The real instruction still follows the advisory section, with no header.
      expect(prompt).to end_with("\n\nfix the bug")
    end

    it 'states nothing about planning when the mode is off' do
      harness.plan = false
      prompt = manager.build_user_prompt('fix the bug')

      expect(prompt).not_to include('Planning mode')
    end
  end

  # issue #601: the working directory and the "## Instruction" header used to ride
  # in EVERY user turn, re-sending a constant path each prompt and wasting context.
  # build_user_prompt now emits only the instruction (trimmed); the working
  # directory lives in the system message (see Harness#build_system_prompt).
  describe 'user prompt is just the instruction (issue #601)' do
    it 'returns only the trimmed instruction when planning is off' do
      harness.plan = false
      prompt = manager.build_user_prompt("  do the thing \n")

      expect(prompt).to eq('do the thing')
    end

    it 'names no working directory and no instruction header' do
      harness.plan = false
      prompt = manager.build_user_prompt('ping')

      expect(prompt).not_to include('Working Directory')
      expect(prompt).not_to include('## Instruction')
    end
  end
end

# issue #869: the soft tier. When in-loop compaction is due, evicting stale
# spilled previews is cheaper than summarizing the whole world - and when the
# eviction alone gets the chain under the trigger WITH HEADROOM, the blunt
# compaction is skipped for that iteration (the next request re-measures the
# reclaimed chain).
# A mid-chain REPLACE breaks the server's prompt prefix, so the tier fires ONLY
# where compaction would and batches every eligible entry into ONE replace.
RSpec.describe SessionManager, 'context reclaim soft tier (issue #869)' do
  let(:log_io) { StringIO.new }
  let(:logger) { Logger.new(log_io) }
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:client) { double('client', chat: { choices: [{ message: { content: 'HANDOFF' } }] }) }

  def with_reclaim_spills(trigger: 2000)
    Dir.mktmpdir do |dir|
      spill = ResultSpill.new(SessionLocator.new(dir, session_id: SESSION_ID))
      harness = double('harness', session: session, client: client, logger: logger,
                       settings: SystemSettings.from_options({ auto_save: false }),
                       tools_payload: nil, context_indicator: nil,
                       model_config: ModelConfig.new({ num_ctx: 1000 }),
                       compact_trigger_tokens: trigger,
                       result_spill: spill,
                       locator: SessionLocator.new(dir, session_id: SESSION_ID))
      manager = described_class.new(harness,
                                    FileList.new([], workdir: dir, logger: Logger.new(File::NULL)),
                                    logger: logger)
      yield manager, spill, dir
    end
  end

  # A chain of +count+ spilled tool results: each is a capped result whose
  # notice names a real spill file (ResultSpill#write). +preview_bytes+ sizes
  # the preview that stays in the chain while the entry is kept.
  def seed_spilled_chain(spill, count, preview_bytes: 20)
    messages = [
      { role: 'system', content: 'system prompt' },
      { role: 'user', content: 'read ten files' }
    ]
    count.times do |i|
      messages << { role: 'assistant', content: nil,
                    tool_calls: [{ id: "t#{i}", function: { name: 'file.read', arguments: '{}' } }] }
      path = spill.write('file.read', i + 1, "full output #{i}")
      messages << { role: 'tool', tool_call_id: "t#{i}",
                    content: "#{'x' * preview_bytes}\n#{OutputBudget.notice(50_000, spill: path)}" }
    end
    session.chain.replace_with(messages)
  end

  def evicted_notes
    session.chain.filter_map do |m|
      m.content if m.is_a?(Chain::ToolResult) && m.content.include?('context reclaimed')
    end
  end

  it 'evicts the stale previews and skips the summary when that gets under the trigger' do
    with_reclaim_spills(trigger: 2000) do |manager, spill, _dir|
      seed_spilled_chain(spill, 8, preview_bytes: 20)

      expect(manager.check_inloop_compaction(2000)).to be(false)

      # No summary call: the reclaim bought enough headroom on its own.
      expect(client).not_to have_received(:chat)
      # 3 oldest evicted (keep newest 5); their bodies are pointer notes.
      expect(evicted_notes.size).to eq(3)
      expect(log_io.string).to include('context reclaim: evicted 3')
    end
  end

  it 'compacts as before when no result is evictable' do
    with_reclaim_spills do |manager, spill, _dir|
      # 3 spilled results sit inside the keep window: nothing to evict.
      seed_spilled_chain(spill, 3, preview_bytes: 20)

      expect(manager.check_inloop_compaction(2000)).to be(true)
      expect(session.chain.map(&:role)).to eq(%w[system user assistant user])
    end
  end

  it 'still compacts when the eviction leaves the chain over the trigger' do
    with_reclaim_spills(trigger: 2000) do |manager, spill, _dir|
      # Big previews: evicting the 3 oldest still leaves the chain over 2000.
      seed_spilled_chain(spill, 8, preview_bytes: 2000)

      expect(manager.check_inloop_compaction(2000)).to be(true)
      # The reclaim ran (3 evicted) AND the compaction ran after it.
      expect(log_io.string).to include('context reclaim: evicted 3')
      expect(session.chain.map(&:role)).to eq(%w[system user assistant user])
    end
  end

  it 'still compacts when the estimate clears the trigger by less than the headroom' do
    with_reclaim_spills(trigger: 2000) do |manager, spill, _dir|
      # Post-reclaim estimate (~1600) sits under the trigger, but within the
      # headroom a chars/4 estimate must clear before the skip is trusted.
      seed_spilled_chain(spill, 8, preview_bytes: 1000)

      expect(manager.check_inloop_compaction(2000)).to be(true)
      expect(log_io.string).to include('context reclaim: evicted 3')
      expect(session.chain.map(&:role)).to eq(%w[system user assistant user])
    end
  end

  it 'reclaim_spilled_previews reports how many bodies it evicted' do
    with_reclaim_spills do |manager, spill, _dir|
      seed_spilled_chain(spill, 8, preview_bytes: 20)

      expect(manager.reclaim_spilled_previews).to eq(3)
      expect(evicted_notes.size).to eq(3)
      # Every evicted entry keeps its call answered.
      expect(session.unanswered_tool_calls).to be_empty
    end
  end

  it 'a failed reclaim does not break the compaction that follows' do
    with_reclaim_spills do |manager, spill, _dir|
      seed_spilled_chain(spill, 8, preview_bytes: 20)
      allow(spill).to receive(:covers?).and_raise(Errno::EACCES, 'read-only file system')

      expect(manager.check_inloop_compaction(2000)).to be(true)
      expect(log_io.string).to include('context reclaim failed')
    end
  end
end

RSpec.describe SessionManager, 'session-level param overrides (issue #219)' do
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:file_list) { FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL)) }
  let(:backend) { double('backend', api_type: :openai, endpoint_path: '/chat/completions') }
  let(:client) { double('client', chat: nil, backend: backend) }
  let(:options) do
    {
      num_ctx: 65_536,
      auto_save: false,
      reasoning_effort: 'medium',
      model_profiles: [
        { name: 'local', reasoning_effort: 'medium', num_ctx: 65_536 }
      ],
      active_profile_id: 'local'
    }
  end
  let(:harness) do
    Class.new do
      attr_accessor :session, :locator, :client, :history
      def initialize(session, client, options)
        @session = session
        @locator = SessionLocator.new(Dir.pwd, session_id: SESSION_ID)
        @client  = client
        @logger  = Logger.new(File::NULL)
        @history = nil
        @settings = SystemSettings.from_options(options)
        @model_config = ModelConfig.new(options)
      end
      attr_reader :settings, :model_config, :logger
      # issue #221: stub mirrors Harness#yolo? / yolo= (save/resume).
      attr_writer :yolo
      def yolo?; @yolo == true; end
      # issue #28: stub mirrors Harness#stream? / stream= (save/resume).
      attr_writer :stream
      def stream?; @stream == true; end
      # issue #303: stub mirrors Harness#output_palette (save_session).
      def output_palette = UI::Palette.fetch(nil)
      # issue #106: stub mirrors Harness#markdown? (save_session).
      attr_writer :markdown
      def markdown?; @markdown == true; end
      # issue #405: stub mirrors Harness#mcp_connected_summary (save_session).
      def mcp_connected_summary = []
      def compact_recent_messages; 6; end
      def compact_auto_threshold; 88; end
      def compact_reserved_tokens; 8192; end
      def compact_trigger_tokens
        @session.compact_trigger(model_config.num_ctx, compact_auto_threshold,
                                 reserved_tokens: compact_reserved_tokens)
      end
      def compact_max_size; SystemSettings::DEFAULT_COMPACT_MAX_SIZE; end
      def context_indicator; nil; end
      def context_indicator_live(_m = nil); nil; end
    end.new(session, client, options)
  end
  let(:manager) { described_class.new(harness, file_list, logger: Logger.new(File::NULL)) }

  it '#param_overrides is memoized (same instance across calls)' do
    expect(manager.param_overrides).to equal(manager.param_overrides)
  end
  it 'setting an override updates options immediately' do
    manager.param_overrides.set('reasoning_effort', 'low')
    expect(options[:reasoning_effort]).to eq('low')
  end

  it 're-applies overrides after a profile change (apply_profile)' do
    manager.param_overrides.set('reasoning_effort', 'low')
    # Simulate: profile resets the option, then restore! is called.
    options[:reasoning_effort] = 'medium'
    manager.param_overrides.restore!
    expect(options[:reasoning_effort]).to eq('low')
  end

  it 'save_session includes param_overrides in the JSON' do
    Dir.mktmpdir do |dir|
      fl = FileList.new([], workdir: dir, logger: Logger.new(File::NULL))
      mgr = described_class.new(harness, fl, logger: Logger.new(File::NULL))
      mgr.param_overrides.set('reasoning_effort', 'low')
      session.add_user('hello')
      mgr.save_job_session

      # param_overrides is the foreground agent's per-agent state, so it lives in
      # that agent's own job session.json (issue #548), not in system.json.
      job_session = SessionLocator.new(Dir.pwd, session_id: SESSION_ID).job_session_file_path(0)
      data = JSON.parse(File.read(job_session))
      expect(data['param_overrides']).to include('reasoning_effort')
    end
  end
end
RSpec.describe SessionManager, 'in-loop compaction (issue #108)' do
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:file_list) { FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL)) }
  let(:backend) { double('backend', api_type: :openai, endpoint_path: '/chat/completions') }
  let(:client) { double('client', chat: nil, backend: backend) }
  let(:result_spill) { double('result_spill', covers?: false, pruned?: false, prune: []) }

  def emit_task
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    job = registry.add_job(kind: :main)
    Worker.new(registry:, job:, logger: Logger.new(File::NULL))
  end

  let(:harness) do
    Class.new do
      attr_accessor :session, :locator, :client
      attr_reader :result_spill

      def initialize(session, client, result_spill)
        @session = session
        @locator = SessionLocator.new(Dir.pwd, session_id: SESSION_ID)
        @client  = client
        @result_spill = result_spill
        @logger  = Logger.new(File::NULL)
        @settings = SystemSettings.from_options({ auto_save: false })
        @model_config = ModelConfig.new({ num_ctx: 1000, auto_save: false })
      end

      attr_reader :settings, :model_config, :logger

      # issue #405: stub mirrors Harness#mcp_connected_summary (save_session).
      def mcp_connected_summary = []

      def compact_max_size
        SystemSettings::DEFAULT_COMPACT_MAX_SIZE
      end

      def compact_auto_threshold
        88
      end

      # issue #151: reserve larger than this tiny window -> percentage
      # trigger wins (880 tokens of the 1000 window).
      def compact_reserved_tokens
        SystemSettings::DEFAULT_COMPACT_RESERVED_TOKENS
      end

      def compact_trigger_tokens
        @session.compact_trigger(model_config.num_ctx, compact_auto_threshold,
                                 reserved_tokens: compact_reserved_tokens)
      end

      def context_indicator
        nil
      end

      def tools_payload
        [{ type: 'function', function: { name: 'test.echo', id: 'test.echo' } }]
      end

      # issue #126: the spinner calls this every frame (with the local chain).
      def context_indicator_live(_messages = nil)
        '🧠 ~0% (1K)'
      end
    end.new(session, client, result_spill)
  end
  let(:manager) { described_class.new(harness, file_list, logger: Logger.new(File::NULL)) }

  # A fixture of the mid-turn working chain. issue #208: the session IS the
  # working chain, so #inloop_chain seeds this into the session's own chain.
  def inloop_messages
    [
      { role: 'system', content: 'system prompt' },
      { role: 'user', content: 'implement feature X' },
      { role: 'assistant', content: nil,
        tool_calls: [{ id: 'call_1', function: { name: 'file.read', arguments: '{}' } }] },
      { role: 'tool', tool_call_id: 'call_1', content: 'sha256: abc\n---\nline 1' },
      { role: 'assistant', content: nil,
        tool_calls: [{ id: 'call_2', function: { name: 'file.patch', arguments: '{}' } }] },
      { role: 'tool', tool_call_id: 'call_2', content: 'ok: applied 1 hunk(s)' }
    ]
  end

  def allow_summary_response(text = 'Goal: implement feature X. Steps done: read and patch foo.rb. Next: run specs.')
    allow(client).to receive(:chat) { { choices: [{ message: { content: text } }] } }
  end

  # issue #801: the working chain IS the session's chain, so a spec seeds it
  # THERE - the manager reads the session's own chain, it is never handed one.
  def seed_inloop_chain
    session.chain.replace_with(inloop_messages)
  end

  it 'does nothing when the last prompt_tokens are below the threshold' do
    seed_inloop_chain
    expect(manager.check_inloop_compaction(400)).to be(false)
    expect(client).not_to have_received(:chat)
    expect(session.chain.size).to eq(6)
  end

  it 'does nothing when there is no real work to summarize yet' do
    session.chain.user('hello').assistant('hi')
    expect(manager.check_inloop_compaction(1000)).to be(false)
    expect(client).not_to have_received(:chat)
  end

  it 'summarizes the FULL chain and drops the verbatim tail' do
    allow_summary_response
    seed_inloop_chain

    captured = nil
    allow(client).to receive(:chat) do |msgs|
      captured = msgs
      { choices: [{ message: { content: 'HANDOFF' } }] }
    end

    result = manager.check_inloop_compaction(1000)
    expect(result).to be(true)

    # The summarization call sees the ENTIRE working chain AS IS - the system
    # message included - plus the instruction prompt. A prompt-prefix cache
    # matches from token 0, so dropping message 0 here would make the call a
    # different prompt instead of a longer version of the one the server just
    # read, and it would re-prefill the whole chain cold (issue #246). The
    # mid-turn tool trail is already committed into the chain as it happened.
    expect(captured.size).to eq(inloop_messages.size + 1)
    expect(captured.first).to eq(inloop_messages.first)
    expect(captured.last[:content]).to match(/Keep it under \d+ words/)
    # The working chain is replaced with a compacted form - the tail
    # (last N messages) is deliberately NOT retained, because retaining it
    # here would drop the rest of the work trail from both the live chain
    # and the persisted session (issue #107).
    expect(session.chain.map(&:role)).to eq(%w[system user assistant user])
  end

  it 'replaces the working chain with [system, summary, ack, continue]' do
    allow_summary_response('HANDOFF TEXT')
    seed_inloop_chain
    chain = session.chain

    # Record the pre-compaction stats so we can verify reset_stats was called.
    session.record_stats(prompt_tokens: 1000, usage: {})

    expect(manager.check_inloop_compaction(1000)).to be(true)

    # The replace lands IN the session's chain object, never a new one: a caller
    # holding the chain across the compaction (TurnRunner does) must not be left
    # holding a stale object.
    expect(session.chain).to be(chain)
    expect(session.chain.map(&:role)).to eq(%w[system user assistant user])
    expect(session.chain[1].content).to include('HANDOFF TEXT')
    expect(session.chain.last.content).to match(/do not repeat/i)
    # Stale pre-compaction stats must be cleared, otherwise auto_compact_due?
    # would immediately trip again on the very tokens that caused compaction.
    expect(session.instance_variable_get(:@last_stats)).to be_nil
  end
  # issue #36 / #208: a mid-turn steering note is already a message in the
  # working chain (= the session's, since the session IS that chain), so the
  # summarization call must see it - no separate carry-over step anymore.
  it 'summarizes a mid-turn steering note that sits in the chain' do
    seed_inloop_chain
    session.chain.user('User note (mid-turn): fix the naming first')

    captured = nil
    allow(client).to receive(:chat) do |msgs|
      captured = msgs
      { choices: [{ message: { content: 'HANDOFF TEXT' } }] }
    end

    expect(manager.check_inloop_compaction(1000)).to be(true)
    expect(captured.map { |m| m[:content].to_s })
      .to include('User note (mid-turn): fix the naming first')
  end
  # The tools half of the same prefix, mid-turn: the summary request must carry
  # the payload the turn itself carried (analysis/246/repro.rb measures it as
  # "tools == the live turn's payload?").
  it 'sends the live tools payload on the in-loop summary call' do
    captured_tools = nil
    allow(client).to receive(:chat) do |_msgs, tools: nil|
      captured_tools = tools
      { choices: [{ message: { content: 'HANDOFF' } }] }
    end

    seed_inloop_chain
    expect(manager.check_inloop_compaction(1000)).to be(true)
    expect(captured_tools).to eq(harness.tools_payload)
  end

  # A summary request that answers with a tool call instead of text is a FAILED
  # compaction, and a failed in-loop compaction must leave a healthy turn alone
  # (the chain keeps its full work trail; the next request simply runs).
  it 'returns false and keeps the chain when the summary call answers with a tool call' do
    seed_inloop_chain
    allow(client).to receive(:chat).and_return({
      choices: [{ message: { content: nil,
                            tool_calls: [{ id: 'x1',
                                          function: { name: 'file.read', arguments: '{}' } }] } }]
    })

    expect(manager.check_inloop_compaction(1000)).to be(false)
    expect(session.chain.map(&:role)).to eq(%w[system user assistant tool assistant tool])
    expect(session.chain.first.to_h).to eq(inloop_messages.first)
  end

  # issue #116: in-loop compaction runs from INSIDE Harness#call_llm, so the
  # send_session wait is still animating. The runner owns the spinner and
  # always keeps one visible while it waits; SessionManager's only protocol
  # entry for that is a single :spinner_detail event (message + live suffix)
  # emitted BEFORE the blocking summary call - it re-points what the
  # already-visible spinner displays, no start/stop pair.
  describe 'outer spinner handling (issue #116, spinner_detail)' do
    def drain_outbox(task)
      events = []
      loop do
        msg = task.poll(0)
        break unless msg
        events << msg
      end
      events
    end

    it 'emits a single spinner_detail (message + live suffix), no start/stop pair' do
      allow_summary_response
      seed_inloop_chain

      # A worker instance (not started) provides the outbox for event capture.
      task = emit_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task

      begin
        result = manager.check_inloop_compaction(1000)
        types = drain_outbox(task).map { |m| m[:type] }

        expect(result).to be(true)
        # One info line, then exactly ONE detail event - no start/stop pair:
        # the runner's spinner is always visible while waiting and the detail
        # only re-points what it displays.
        expect(types).to eq(%i[compact spinner_detail])
      ensure
        Thread.current[:harness_worker] = old_current
      end
    end

    it 'emits the same spinner_detail event even without an active wait context' do
      allow_summary_response
      seed_inloop_chain

      task = emit_task
      old_current = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      begin
        result = manager.check_inloop_compaction(1000)
        types = drain_outbox(task).map { |m| m[:type] }

        expect(result).to be(true)
        expect(types).to eq(%i[compact spinner_detail])
      ensure
        Thread.current[:harness_worker] = old_current
      end
    end
  end
end

# issue #131: the full reasoning and content of EVERY LLM response go to
# harness.log unconditionally (not gated on --verbose) - the log is the
# authoritative record of what the model said. Empty sections are labeled
# "(none)" instead of leaving blank "--- reasoning ---" blocks.
RSpec.describe SessionManager, '#log_response (issue #131)' do
  let(:harness) do
    double('harness', logger: Logger.new(File::NULL),
           locator: SessionLocator.new(Dir.pwd, session_id: SESSION_ID))
  end
  let(:manager) { described_class.new(harness, FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL)), logger: harness.logger) }

  it 'logs the reasoning and content sections to harness.log' do
    expect(harness.logger).to receive(:info).with("--- reasoning ---\nlet me think...")
    expect(harness.logger).to receive(:info).with("--- response ---\nall done")

    manager.log_response(reasoning: 'let me think...', content: 'all done')
  end

  it 'labels empty sections as (none)' do
    expect(harness.logger).to receive(:info).with("--- reasoning ---\n(none)")
    expect(harness.logger).to receive(:info).with("--- response ---\nfinal answer")

    manager.log_response(reasoning: nil, content: 'final answer')
  end
end

# issue #139: compaction must log exactly which messages SURVIVED so the
# retained window is inspectable from harness.log instead of a guess.
RSpec.describe SessionManager, 'retained-window logging (issue #139)' do
  let(:log_io) { StringIO.new }
  let(:logger) { Logger.new(log_io) }

  describe '#compact_session (end-of-turn)' do
    let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
    # issue #178: summary longer than the old ~80-char preview cut, so a
    # regression to truncated logging would fail this expectation.
    let(:long_summary) { 'x' * 120 }
    let(:client) { double('client', chat: { choices: [{ message: { content: long_summary } }] }) }
    let(:harness) do
      double('harness', session: session, client: client, logger: logger,
             settings: SystemSettings.from_options({ compact_recent: 2 }),
             tools_payload: nil,
             context_indicator: 'ctx 1/65536 (0%)',
             locator: SessionLocator.new(Dir.pwd, session_id: SESSION_ID))
    end
    let(:manager) { described_class.new(harness, FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL)), logger: logger) }

    it 'logs the retained tail to harness.log' do
      4.times { |i| session.add_user("msg #{i}"); session.add_assistant("reply #{i}") }

      manager.compact_session

      # issue #178: each surviving message is logged as "role:\n<full content>".
      # The full post-compaction chain is dumped (summary first), so the
      # retained tail comes after the summary + ack messages.
      expect(log_io.string).to include(
        "user:\nmsg 3\nassistant:\nreply 3"
      )
      # issue #178: the summary itself is logged in full, not truncated.
      expect(log_io.string).to include("This is a summary of our previous conversation:\n\n#{long_summary}")
    end
  end

  describe '#check_inloop_compaction (mid-turn)' do
    let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
    let(:client) { double('client', chat: { choices: [{ message: { content: 'HANDOFF' } }] }) }
    let(:model_config) { ModelConfig.new({ num_ctx: 1000 }) }
    let(:settings) { SystemSettings.from_options({ auto_save: false }) }
    let(:result_spill) { double('result_spill', covers?: false, pruned?: false, prune: []) }
    let(:harness) do
      double('harness', session: session, client: client, logger: logger,
             model_config: model_config, settings: settings,
             compact_trigger_tokens: 1, compact_max_size: SystemSettings::DEFAULT_COMPACT_MAX_SIZE,
             tools_payload: nil, result_spill:,
             locator: SessionLocator.new(Dir.pwd, session_id: SESSION_ID))
    end
    let(:manager) { described_class.new(harness, FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL)), logger: logger) }

    it 'logs the fresh post-compaction chain to harness.log' do
      session.chain.replace_with([
        { role: 'system', content: 'system prompt' },
        { role: 'user', content: 'implement X' },
        { role: 'assistant', content: nil,
          tool_calls: [{ id: 't1', function: { name: 'x', id: 'x' } }] },
        { role: 'tool', tool_call_id: 't1', content: 'r1' },
        { role: 'assistant', content: 'done' }
      ])

      expect(manager.check_inloop_compaction(1000)).to be(true)

      # issue #178: the system prompt is identical every compaction - it
      # must NOT be part of the dump.
      expect(log_io.string).not_to include('system:')
      # issue #178: content is logged in full (no ~80-char preview cut),
      # so the summary is actually inspectable from the log.
      # The in-loop chain has no retained tail - the log shows the fresh
      # [summary, ack, continue] chain instead.
      expect(log_io.string).to include(
        "user:\nThis is a summary of our previous conversation:\n\nHANDOFF"
      )
    end
  end
end

# issue #208: /retry must be able to RESUME a turn that died mid-loop. The
# session is the working chain, so the trail (assistant tool_calls + tool
# results) is already in it when the LLM call fails - before this fix only a
# trailing user prompt counted as "pending" and /retry replayed the prompt
# from zero ("give continue and figure out what you were doing yourself").
RSpec.describe SessionManager, '#retry (issue #208)' do
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:file_list) { FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL)) }
  let(:backend) { double('backend', api_type: :openai, endpoint_path: '/chat/completions') }
  let(:client) { double('client', chat: nil, backend: backend) }
  let(:sent_chains) { [] }
  let(:harness) do
    Class.new do
      attr_reader :session, :client, :logger, :locator

      def initialize(session, client, logger, sent_chains)
        @session = session
        @locator = SessionLocator.new(Dir.pwd, session_id: SESSION_ID)
        @client  = client
        @logger  = logger
        @sent    = sent_chains
        @settings = SystemSettings.from_options({ auto_save: false })
        @model_config = ModelConfig.new({ num_ctx: 65_536 })
      end

      attr_reader :settings, :model_config

      # issue #405: stub mirrors Harness#mcp_connected_summary (save_session).
      def mcp_connected_summary = []

      def compact_auto_threshold
        SystemSettings::DEFAULT_COMPACT_AUTO_THRESHOLD
      end

      def compact_reserved_tokens
        SystemSettings::DEFAULT_COMPACT_RESERVED_TOKENS
      end

      def call_llm(**)
        # The wire boundary: a turn sends the chain's HASHES, not its Messages.
        @sent << @session.chain.to_h_array
        { reasoning: nil, content: 'ok', stats: {} }
      end

      # issue #430: #retry must NOT discard (it continues the same turn), so
      # this double tracks what a discard would have taken.
      attr_reader :discarded

      def report_discarded_note(note)
        return nil if note.nil?

        (@discarded ||= []) << note
        note
      end

      def emit_stats(_stats); end
    end.new(session, client, Logger.new(File::NULL), sent_chains)
  end
  let(:manager) { described_class.new(harness, file_list, logger: Logger.new(File::NULL)) }

  def seed_midloop_failure
    session.add_user('implement feature X')
    session.add_assistant_message(
      { role: 'assistant', content: nil,
        tool_calls: [{ id: 'call_1', function: { name: 'file.read', arguments: '{}' } }] }
    )
    session.chain.tool_result({ role: 'tool', tool_call_id: 'call_1', content: 'line 1' })
  end

  it 'still retries an unanswered user prompt' do
    session.add_user('do the thing')

    expect { manager.retry }.not_to raise_error
    expect(sent_chains.size).to eq(1)
  end

  it 'refuses to retry a chain that ends on an answered reply' do
    session.add_user('do the thing')
    session.add_assistant('done')

    expect { manager.retry }.to raise_error(HarnessError, /answered reply/)
    expect(sent_chains).to be_empty
  end

  it 'resumes a turn that died on a tool result (the trail is re-sent)' do
    seed_midloop_failure
    allow(session).to receive(:auto_compact_due?).and_return(false)

    manager.retry

    expect(sent_chains.size).to eq(1)
    sent = sent_chains.first
    expect(sent.map { |m| m[:role] })
      .to eq(%w[system user assistant tool])
    expect(sent.last).to eq(role: 'tool', tool_call_id: 'call_1', content: 'line 1')
  end

  it 'resumes a turn that died right after an unanswered tool_calls answer' do
    session.add_user('implement feature X')
    session.add_assistant_message(
      { role: 'assistant', content: nil,
        tool_calls: [{ id: 'call_1', function: { name: 'file.read', arguments: '{}' } }] }
    )
    allow(session).to receive(:auto_compact_due?).and_return(false)

    manager.retry

    expect(sent_chains.first.map { |m| m[:role] })
      .to eq(%w[system user assistant])
  end

  # issue #430: /retry resumes the SAME turn, so a steering note typed during
  # that turn must survive the retry and stay injectable - unlike a fresh
  # prompt, which discards a leftover.
  it 'keeps a pending note across a retry (the same turn continues)' do
    seed_midloop_failure
    held = JobRegistry.new(logger: Logger.new(File::NULL)).add_job(kind: :main)
    held.submit('steer the retry')
    manager.owner_job = held
    allow(session).to receive(:auto_compact_due?).and_return(false)

    manager.retry

    expect(harness.discarded).to be_nil
    expect(held.take_held_notes).to eq([['steer the retry', :note]])
  end
end

# issue #449: image support is a property of the ACTIVE model profile, read per
# turn, so a /model switch between a vision and a text profile changes what the
# next tool result does with its image. No profiles configured = a raw model id
# the harness knows nothing about = text-only (the safe reading of an unknown).
RSpec.describe SessionManager, 'vision and image limits (issue #449)' do
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:file_list) { FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL)) }
  let(:backend) { double('backend', api_type: :openai, endpoint_path: '/chat/completions') }
  let(:client) { double('client', chat: nil, backend: backend) }

  def manager_with(options)
    harness = Class.new do
      attr_reader :options, :settings, :model_config, :logger, :session, :locator, :client, :history
      def initialize(session, client, options)
        @session = session
        @locator = SessionLocator.new(Dir.pwd, session_id: SESSION_ID)
        @client  = client
        @options = options
        @settings = SystemSettings.from_options(options)
        @model_config = ModelConfig.new(options)
        @logger  = Logger.new(File::NULL)
        @history = nil
      end
      def forget_last_rate; end
    end.new(session, client, options)
    described_class.new(harness, file_list, logger: Logger.new(File::NULL))
  end

  it 'is text-only when no profiles are configured (a raw -m id)' do
    mgr = manager_with(model: 'some-model', active_profile_id: nil)

    expect(mgr.active_profile).to be_nil
    expect(mgr.vision?).to be(false)
  end

  it 'is text-only for a profile that did not declare vision' do
    mgr = manager_with(
      model: 'qwen', active_profile_id: 'local',
      model_profiles: [{ name: 'local', vision: false }])

    expect(mgr.vision?).to be(false)
  end

  it 'reports vision for the active profile that declared it' do
    mgr = manager_with(
      model: 'vision', active_profile_id: 'v',
      model_profiles: [{ name: 'v', vision: true }])

    expect(mgr.vision?).to be(true)
  end

  it 'takes the image limits from the active profile when it declares its own' do
    mgr = manager_with(
      model: 'vis', active_profile_id: 'v',
      model_profiles: [
        { name: 'v', model: 'vis', vision: true,
          mcp_images: { inline_max_bytes: 900, inline_max_images: 1, inline_max_tokens: 200 } }])

    expect(mgr.image_limits).to eq(
      inline_max_bytes: 900, inline_max_images: 1, inline_max_tokens: 200)
  end

  it 'falls back to the config-level limits when the profile says nothing' do
    mgr = manager_with(
      model: 'vis', active_profile_id: 'v',
      mcp_image_limits: { inline_max_bytes: 500, inline_max_images: 2, inline_max_tokens: 100 },
      model_profiles: [{ name: 'v', vision: true, mcp_images: nil }])

    expect(mgr.image_limits).to eq(
      inline_max_bytes: 500, inline_max_images: 2, inline_max_tokens: 100)
  end

  it 'falls back to the built-in defaults when neither names a budget' do
    mgr = manager_with(model: 'vis', active_profile_id: 'v',
                       model_profiles: [{ name: 'v', vision: true }])

    expect(mgr.image_limits).to eq(HarnessConfig::MCP_IMAGE_LIMIT_DEFAULTS)
  end

  # A /model switch propagates the profile's vision flag and budget into the
  # shared options hash so the backend and the per-turn ImageDelivery see them.
  it 'apply_profile propagates vision and the image budget' do
    mgr = manager_with(model: 'qwen', active_profile_id: 'plain',
                       model_profiles: [
                         { name: 'plain', id: 'plain' },
                         { name: 'eyes', model: 'vis', vision: true,
                           mcp_images: { inline_max_images: 3 } }])
    target = mgr.send(:find_profile, 'eyes')
    mgr.send(:apply_profile, target)

    # The backend reads options[:vision]; ImageDelivery reads image_limits.
    expect(mgr.vision?).to be(true)
    expect(mgr.image_limits[:inline_max_images]).to eq(3)
  end

  # Resume / /model switch of a profile that declares NO 'mcp_images:' block
  # (a strata profile inheriting the global budget). apply_profile used to
  # write profile[:mcp_images] (nil) straight into options, clobbering the
  # config-level block loaded at startup; image_limits then fell through to
  # the built-in 40000 default instead of the configured value.
  it 'apply_profile preserves the config-level budget for a profile with no block' do
    global = { inline_max_bytes: 1_500_000, inline_max_images: 4, inline_max_tokens: 80_000 }
    mgr = manager_with(
      model: 'qwen', active_profile_id: 'plain',
      mcp_image_limits: global,
      model_profiles: [
        { name: 'plain', id: 'plain' },
        { name: 'strata', vision: true, mcp_images: nil }])
    target = mgr.send(:find_profile, 'strata')
    mgr.send(:apply_profile, target)

    # The backend reads options[:vision]; ImageDelivery reads image_limits,
    # whose profile term is now nil and must fall back to the preserved global.
    expect(mgr.vision?).to be(true)
    expect(mgr.image_limits[:inline_max_tokens]).to eq(80_000)
  end
end

# issue #595: a job spill dir grew without bound. Compaction is the moment a spill
# stops being reachable (the tool result that named its path leaves the chain), so
# that is where the window is enforced.
RSpec.describe SessionManager, 'spill-window pruning (issue #595)' do
  let(:log_io) { StringIO.new }
  let(:logger) { Logger.new(log_io) }
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:client) { double('client', chat: { choices: [{ message: { content: 'HANDOFF' } }] }) }

  def with_spills(keep:, count:)
    Dir.mktmpdir do |dir|
      spill = ResultSpill.new(SessionLocator.new(dir, session_id: SESSION_ID), keep:)
      count.times { |i| spill.write('shell.run', i + 1, "output #{i}") }
      harness = double('harness', session: session, client: client, logger: logger,
                       settings: SystemSettings.from_options({ compact_recent: 2 }),
                       tools_payload: nil, context_indicator: nil,
                       model_config: ModelConfig.new({ num_ctx: 1000 }),
                       compact_trigger_tokens: 1,
                       result_spill: spill,
                       locator: SessionLocator.new(dir, session_id: SESSION_ID))
      yield described_class.new(harness, FileList.new([], workdir: dir, logger: Logger.new(File::NULL)), logger: logger), spill, dir
    end
  end

  def spill_names(dir)
    Dir.glob(File.join(dir, '.harness', 'sessions', SESSION_ID, 'jobs', '0',
                       'results', '*.txt')).map { |p| File.basename(p) }.sort
  end

  it 'prunes the job spill dir on compact_session, keeping the newest window' do
    with_spills(keep: 3, count: 7) do |manager, _spill, dir|
      4.times { |i| session.add_user("msg #{i}") }

      manager.compact_session

      expect(spill_names(dir)).to eq(%w[shell.run-5.txt shell.run-6.txt shell.run-7.txt])
      expect(log_io.string).to include('spill files pruned: 4')
    end
  end

  it 'prunes on in-loop compaction too' do
    with_spills(keep: 2, count: 5) do |manager, _spill, dir|
      session.chain.replace_with([
        { role: 'system', content: 'system prompt' },
        { role: 'user', content: 'implement X' },
        { role: 'assistant', content: nil,
          tool_calls: [{ id: 't1', function: { name: 'x', id: 'x' } }] },
        { role: 'tool', tool_call_id: 't1', content: 'r1' },
        { role: 'assistant', content: 'done' }
      ])

      expect(manager.check_inloop_compaction(1000)).to be(true)
      expect(spill_names(dir)).to eq(%w[shell.run-4.txt shell.run-5.txt])
    end
  end

  it 'leaves the dir alone when it is already inside the window' do
    with_spills(keep: 10, count: 3) do |manager, _spill, dir|
      4.times { |i| session.add_user("msg #{i}") }

      manager.compact_session

      expect(spill_names(dir).size).to eq(3)
      expect(log_io.string).not_to include('spill files pruned')
    end
  end

  # A harness double (or a sub-agent harness) with no spill must still compact.
  it 'compacts normally when the harness exposes no spill' do
    harness = double('harness', session: session, client: client, logger: logger,
                     settings: SystemSettings.from_options({ compact_recent: 2 }),
                     tools_payload: nil, context_indicator: nil,
                     locator: SessionLocator.new(Dir.pwd, session_id: SESSION_ID))
    manager = described_class.new(harness, FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL)), logger: logger)
    4.times { |i| session.add_user("msg #{i}") }

    expect { manager.compact_session }.not_to raise_error
    expect(session.chain.size).to be < 9
  end

  it 'a failed prune does not fail the compaction' do
    with_spills(keep: 1, count: 3) do |manager, spill, _dir|
      allow(spill).to receive(:prune).and_raise(Errno::EACCES, 'read-only file system')
      4.times { |i| session.add_user("msg #{i}") }

      expect { manager.compact_session }.not_to raise_error
      expect(log_io.string).to include('spill prune failed')
    end
  end
end

# issue #611: a compaction drops the pre-compaction chain out of session.json.
# Each compaction parks that chain in the job's own trace dir (one file per
# compaction), reports the path on auto/manual compact, and trims the dir to a
# newest window - the same per-job-dir-bounded-at-compaction shape as spills.
RSpec.describe SessionManager, 'compaction-trace archiving (issue #611)' do
  let(:log_io) { StringIO.new }
  let(:logger) { Logger.new(log_io) }
  let(:session) { Session.new('system prompt', file_cache: SessionFileCache.new) }
  let(:client) { double('client', chat: { choices: [{ message: { content: 'HANDOFF' } }] }) }

  def emit_task
    registry = JobRegistry.new(logger: Logger.new(File::NULL))
    job = registry.add_job(kind: :main)
    Worker.new(registry:, job:, logger: Logger.new(File::NULL))
  end

  def drain(task)
    events = []
    loop do
      msg = task.poll(0)
      break unless msg
      events << msg
    end
    events
  end

  def with_traces(keep:, count:)
    Dir.mktmpdir do |dir|
      archive = CompactArchive.new(SessionLocator.new(dir, session_id: SESSION_ID), keep:)
      count.times { |i| archive.write([{ role: 'user', content: "old #{i}" }]) }
      result_spill = double('result_spill', covers?: false, pruned?: false, prune: [])
      harness = double('harness', session: session, client: client, logger: logger,
                       settings: SystemSettings.from_options({ compact_recent: 2 }),
                       tools_payload: nil, context_indicator: nil,
                       model_config: ModelConfig.new({ num_ctx: 1000 }),
                       compact_trigger_tokens: 1,
                       compact_archive: archive,
                       result_spill:, locator: SessionLocator.new(dir, session_id: SESSION_ID))
      yield described_class.new(harness, FileList.new([], workdir: dir, logger: Logger.new(File::NULL)), logger: logger), archive, dir
    end
  end

  def trace_dir(dir)
    File.join(dir, '.harness', 'sessions', SESSION_ID, 'jobs', '0', 'compacts')
  end

  def trace_names(dir)
    Dir.glob(File.join(trace_dir(dir), '*.json')).map { |p| File.basename(p) }
       .sort_by { |n| n[/-(\d+)\.json/, 1].to_i }
  end

  it 'parks the pre-compaction chain in the job trace dir on compact_session' do
    with_traces(keep: 10, count: 0) do |manager, _archive, dir|
      4.times { |i| session.add_user("msg #{i}"); session.add_assistant("reply #{i}") }

      manager.compact_session

      expect(trace_names(dir)).to eq(['compact-1.json'])
      expect(log_io.string).to include('compaction trace saved')
      data = JSON.parse(File.read(File.join(trace_dir(dir), 'compact-1.json')),
                        symbolize_names: true)
      expect(data.map { |m| m[:content] }).to include('msg 0', 'reply 3')
    end
  end

  it 'prunes the trace dir to the newest window on compact' do
    with_traces(keep: 3, count: 4) do |manager, _archive, dir|
      4.times { |i| session.add_user("msg #{i}") }

      manager.compact_session

      # 4 pre-parked traces + 1 this compaction = 5; the window keeps the newest 3.
      expect(trace_names(dir)).to eq(%w[compact-3.json compact-4.json compact-5.json])
    end
  end

  it 'archives the work trail on in-loop compaction too' do
    with_traces(keep: 10, count: 0) do |manager, _archive, dir|
      session.chain.replace_with([
        { role: 'system', content: 'system prompt' },
        { role: 'user', content: 'implement X' },
        { role: 'assistant', content: nil,
          tool_calls: [{ id: 't1', function: { name: 'x', arguments: '{}' } }] },
        { role: 'tool', tool_call_id: 't1', content: 'r1' },
        { role: 'assistant', content: 'done' }
      ])

      expect(manager.check_inloop_compaction(1000)).to be(true)

      expect(trace_names(dir)).to eq(['compact-1.json'])
      data = JSON.parse(File.read(File.join(trace_dir(dir), 'compact-1.json')),
                        symbolize_names: true)
      # The system message is not parked; the work trail (messages[1..]) is.
      expect(data.map { |m| m[:role] }).to eq(%w[user assistant tool assistant])
    end
  end

  it 'reports where the old chain was saved (auto or manual compact)' do
    with_traces(keep: 10, count: 0) do |manager, _archive, _dir|
      task = emit_task
      old = Thread.current[:harness_worker]
      Thread.current[:harness_worker] = task
      begin
        4.times { |i| session.add_user("msg #{i}"); session.add_assistant('r') }
        manager.compact_session
      ensure
        Thread.current[:harness_worker] = old
      end

      note = drain(task).find { |e| e[:type] == :compact && e.dig(:content, :label) == 'trace' }
      expect(note).not_to be_nil
      expect(note[:content][:message])
        .to include(File.join('jobs', '0', 'compacts', 'compact-1.json'))
    end
  end

  it 'a failed trace write does not fail the compaction' do
    with_traces(keep: 10, count: 0) do |manager, archive, _dir|
      allow(archive).to receive(:write).and_raise(Errno::EACCES, 'read-only file system')
      4.times { |i| session.add_user("msg #{i}"); session.add_assistant("reply #{i}") }

      expect { manager.compact_session }.not_to raise_error
      expect(session.chain.size).to be < 9
    end
  end

  # A harness double (or a sub-agent harness) without an archive still compacts -
  # the archive call is guarded by respond_to?, so the gate is that check alone.
  it 'compacts without a trace when the harness exposes no archive' do
    harness = double('harness', session: session, client: client, logger: logger,
                     settings: SystemSettings.from_options({ compact_recent: 2 }),
                     tools_payload: nil, context_indicator: nil,
                     locator: SessionLocator.new(Dir.pwd, session_id: SESSION_ID))
    manager = described_class.new(harness, FileList.new([], workdir: Dir.pwd, logger: Logger.new(File::NULL)), logger: logger)
    4.times { |i| session.add_user("msg #{i}") }

    expect { manager.compact_session }.not_to raise_error
    expect(session.chain.size).to be < 9
  end
end
