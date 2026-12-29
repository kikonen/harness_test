# frozen_string_literal: true

require_relative 'turn_engine_spec_support'

RSpec.describe TurnEngine, 'system prompt and async job self-save (issues #223, #341)' do
  include TurnEngineSpecSupport

  # A tool loop that runs for an hour never reaches pre-send or post-turn, so the
  # turn's own iteration writes this job's session at a fixed cadence.
  describe 'a live tool loop saves its own chain (issue #548 F)' do
    let(:turn_engine) { build_turn_engine_with_responses }

    def loop_saves(manager)
      # The gates and the write live on the saver (#588): stub it there and
      # rewind ITS interval clock - the manager only delegates.
      saver = manager.instance_variable_get(:@saver)
      saves = 0
      allow(saver).to receive(:save_job_session) { saves += 1 }
      # Long ago: the interval HAS elapsed, so the cadence lets this one through.
      saver.instance_variable_set(:@last_autosave,
                                  Process.clock_gettime(Process::CLOCK_MONOTONIC) - 3600)
      -> { saves }
    end

    it 'writes the job session when the loop interval has passed' do
      turn_engine.session.add_user('prompt')
      saves = loop_saves(turn_engine.session_manager)

      turn_engine.session_manager.maybe_save_during_loop

      expect(saves.call).to eq(1)
    end

    it 'saves nothing when auto_save is off' do
      turn_engine.session.add_user('prompt')
      allow(turn_engine.settings).to receive(:auto_save_enabled?).and_return(false)
      saves = loop_saves(turn_engine.session_manager)

      turn_engine.session_manager.maybe_save_during_loop

      expect(saves.call).to eq(0)
    end
  end


  describe '#read_system_prompt (issue #223)' do
    # issue #342: a prompt file is the first message of every chain, so it is a
    # read boundary. The read-level examples (default file, custom file,
    # missing-file fallback, byte normalization) live with the builder in
    # spec/lib/system_prompt_builder_spec.rb. The assertion that catches the
    # CLASS is the chain-level one below - a prompt-encoding assertion alone
    # would still pass if the bad string were rebuilt somewhere else.
    it 'normalizes a configured system_file whose bytes are not valid UTF-8' do
      path = File.join(workdir, 'sys.txt')
      File.binwrite(path, "You are a caf\xe9 helper\n")
      turn_engine = build_turn_engine(system_file: path)

      expect(turn_engine.session.system_prompt.valid_encoding?).to be(true)
    end

    it 'keeps the session chain JSON-serializable after a damaged prompt file' do
      path = File.join(workdir, 'sys.txt')
      File.binwrite(path, "You are a caf\xe9 helper\n")
      turn_engine = build_turn_engine(system_file: path)
      turn_engine.session.add_user('go')

      # JSON.generate is both the request body and the session save: this is
      # where the unnormalized read used to raise (JSON::GeneratorError).
      expect { JSON.generate(turn_engine.session.chain.to_a) }.not_to raise_error
    end
  end

  # issue #341: harness.md is the file the harness is INVITED to edit, so a bad
  # byte is ordinary work, not an exotic input. Its content is the tail of the
  # FIRST message of every chain, so this read is a boundary too.
  describe '#build_system_prompt (issue #341)' do
    def damaged_rules(dir)
      File.binwrite(File.join(dir, 'harness.md'), "rule caf\xe9 keep 90 cols\n")
    end

    it 'builds a valid-UTF-8 prompt from a harness.md carrying an invalid byte' do
      damaged_rules(workdir)
      turn_engine = build_turn_engine
      prompt  = turn_engine.session.system_prompt

      expect(prompt.valid_encoding?).to be(true)
      expect(prompt).to include('## Project-Specific Rules')
      # Asserted ON BYTES (the #318 rule): the undecodable one is the replacement.
      expect(prompt).to include('rule caf? keep 90 cols')
    end

    it 'names what it replaced, so the repair is not silent' do
      damaged_rules(workdir)
      turn_engine = build_turn_engine

      expect(turn_engine.rules_repair_note)
        .to eq('1 invalid byte replaced - harness.md is not valid UTF-8')
    end

    it 'reports no repair for a clean harness.md' do
      File.write(File.join(workdir, 'harness.md'), "rule keep 90 cols\n")
      turn_engine = build_turn_engine

      expect(turn_engine.rules_repair_note).to be_nil
      expect(turn_engine.session.system_prompt).to include('rule keep 90 cols')
    end

    # The mid-session shape the issue calls WORSE: the file goes bad while the run
    # is live, so the failure surfaced on the NEXT prompt (run_prompt calls
    # check_rules_reload). utime keeps the mtime change deterministic.
    it 'survives a harness.md that turned invalid mid-session (reload path)' do
      File.write(File.join(workdir, 'harness.md'), "rule one\n")
      turn_engine = build_turn_engine
      damaged_rules(workdir)
      past = Time.now - 120
      File.utime(past, past, File.join(workdir, 'harness.md'))

      expect { turn_engine.session_manager.check_rules_reload }.not_to raise_error
      expect(turn_engine.session.system_prompt.valid_encoding?).to be(true)
      expect(turn_engine.session.system_prompt).to include('rule caf? keep 90 cols')
      expect(turn_engine.rules_repair_note).to include('1 invalid byte')
    end
  end

  # issue #601: the working directory used to ride in EVERY user turn. It now
  # lives in the system message - the one channel sent exactly once, rebuilt on a
  # rules re-read and a resume, and kept through compaction.
  describe '#build_system_prompt working directory (issue #601)' do
    it 'states the run working directory once in the system message' do
      turn_engine = build_turn_engine
      prompt  = turn_engine.session.system_prompt

      expect(prompt).to include("## Working Directory\n\n#{workdir}")
      expect(prompt.scan('## Working Directory').size).to eq(1)
    end

    it 'keeps the working directory alongside the project rules when harness.md exists' do
      File.write(File.join(workdir, 'harness.md'), "rule keep 90 cols\n")
      turn_engine = build_turn_engine
      prompt  = turn_engine.session.system_prompt

      expect(prompt).to include("## Working Directory\n\n#{workdir}")
      expect(prompt).to include('## Project-Specific Rules')
      # Stated once even with the rules tail appended.
      expect(prompt.scan('## Working Directory').size).to eq(1)
    end
  end

  # issue #705: the verbose prompt dump used to write the whole system prompt to
  # context.log every turn. It now logs this manifest - each section's size plus
  # the working directory - so the log shows WHICH prompt/rules loaded without a
  # constant multi-KB body that buries it.
  describe '#system_prompt_manifest (issue #705)' do
    it 'reports the working directory and each section size, not the body' do
      sys = File.join(workdir, 'sys.txt')
      File.write(sys, 'A' * 100)
      File.write(File.join(workdir, 'harness.md'), 'B' * 250)
      turn_engine = build_turn_engine(system_file: sys)

      manifest = turn_engine.system_prompt_manifest

      expect(manifest).to include("workdir #{workdir}")
      expect(manifest).to include('base 100ch')
      expect(manifest).to include('harness.md 250ch')
      expect(manifest).to match(/total \d+ch/)
      # A manifest, not a dump: the prompt and rule text must not leak in.
      expect(manifest).not_to include('AAAA')
      expect(manifest).not_to include('BBBB')
    end

    it 'reports zero rules when harness.md is absent' do
      sys = File.join(workdir, 'sys.txt')
      File.write(sys, 'A' * 100)
      turn_engine = build_turn_engine(system_file: sys)

      expect(turn_engine.system_prompt_manifest).to include('harness.md 0ch')
    end
  end

  describe '#format_elapsed (issue #226)' do
    it 'returns seconds with 2dp when under 60s' do
      expect(build_turn_engine.format_elapsed(42.37)).to eq('42.37s')
    end

    it 'returns a bare integer seconds value' do
      expect(build_turn_engine.format_elapsed(5)).to eq('5.0s')
    end

    it 'returns minutes + seconds (comma decimal) at 60s and above' do
      expect(build_turn_engine.format_elapsed(60.0)).to eq('1m 00,00s')
    end

    it 'handles the canonical 5099.17s from issue #226' do
      expect(build_turn_engine.format_elapsed(5099.17)).to eq('84m 59,17s')
    end

    it 'rounds the sub-minute remainder to 2dp' do
      expect(build_turn_engine.format_elapsed(61.004)).to eq('1m 01,00s')
    end
  end

  describe 'max_tool_iterations resolved in SystemSettings (issue #226)' do
    it 'defaults to 200 when the option is not set' do
      expect(build_turn_engine.settings.max_tool_iterations).to eq(200)
    end

    it 'reads from options when set' do
      expect(build_turn_engine(max_tool_iterations: 50).settings.max_tool_iterations).to eq(50)
    end

    it 'raises ToolLoopError once the configurable limit is exceeded' do
      # The scripted client plays endless tool rounds; with a limit of 2 the
      # loop is aborted before the third iteration.
      rounds = [
        { content: nil, tool_calls: [{ id: 'c1', function: { name: 'test.echo', arguments: '{"text":"a"}' } }] },
        { content: nil, tool_calls: [{ id: 'c2', function: { name: 'test.echo', arguments: '{"text":"b"}' } }] },
        { content: nil, tool_calls: [{ id: 'c3', function: { name: 'test.echo', arguments: '{"text":"c"}' } }] }
      ]
      turn_engine = build_turn_engine_with_responses(rounds, max_tool_iterations: 2)

      expect { turn_engine.call_llm }.to raise_error(ToolLoopError, /exceeded max tool iterations \(2\)/)
    end
  end

  # issue #303: the rendered-output palette is resolved once, at construction,
  # so the drain loop never re-resolves a name per line.
end

