# frozen_string_literal: true

require_relative 'harness_spec_support'

RSpec.describe Harness, 'system prompt and async job self-save (issues #223, #341)' do
  include HarnessSpecSupport

  # A tool loop that runs for an hour never reaches pre-send or post-turn, so the
  # turn's own iteration writes this job's session at a fixed cadence.
  describe 'a live tool loop saves its own chain (issue #548 F)' do
    let(:harness) { build_harness_with_responses }

    def loop_saves(manager)
      saves = 0
      allow(manager).to receive(:save_job_session) { saves += 1 }
      # Long ago: the interval HAS elapsed, so the cadence lets this one through.
      manager.instance_variable_set(:@last_autosave,
                               Process.clock_gettime(Process::CLOCK_MONOTONIC) - 3600)
      -> { saves }
    end

    it 'writes the job session when the loop interval has passed' do
      harness.session.add_user('prompt')
      saves = loop_saves(harness.session_manager)

      harness.session_manager.maybe_save_during_loop

      expect(saves.call).to eq(1)
    end

    it 'saves nothing when auto_save is off' do
      harness.session.add_user('prompt')
      allow(harness.settings).to receive(:auto_save_enabled?).and_return(false)
      saves = loop_saves(harness.session_manager)

      harness.session_manager.maybe_save_during_loop

      expect(saves.call).to eq(0)
    end
  end


  describe '#read_system_prompt (issue #223)' do
    it 'reads the built-in default file when no system_file option is set' do
      harness = build_harness(system_file: nil)

      expect(harness.send(:read_system_prompt))
        .to eq(File.read(Harness::DEFAULT_SYSTEM_PROMPT_FILE))
    end

    # issue #342: a prompt file is the first message of every chain, so it is a
    # read boundary. The assertion that catches the CLASS is the chain-level one
    # below it - a prompt-encoding assertion alone would still pass if the bad
    # string were rebuilt somewhere else.
    it 'normalizes a configured system_file whose bytes are not valid UTF-8' do
      path = File.join(workdir, 'sys.txt')
      File.binwrite(path, "You are a caf\xe9 helper\n")
      harness = build_harness(system_file: path)

      prompt = harness.send(:read_system_prompt)
      expect(prompt.valid_encoding?).to be(true)
      expect(harness.session.system_prompt.valid_encoding?).to be(true)
    end

    it 'keeps the session chain JSON-serializable after a damaged prompt file' do
      path = File.join(workdir, 'sys.txt')
      File.binwrite(path, "You are a caf\xe9 helper\n")
      harness = build_harness(system_file: path)
      harness.session.add_user('go')

      # JSON.generate is both the request body and the session save: this is
      # where the unnormalized read used to raise (JSON::GeneratorError).
      expect { JSON.generate(harness.session.chain.to_a) }.not_to raise_error
    end

    it 'reads the configured system_file when it exists' do
      path = File.join(workdir, 'my_prompt.txt')
      File.write(path, "custom prompt #{path}")
      harness = build_harness(system_file: path)

      expect(harness.send(:read_system_prompt)).to eq("custom prompt #{path}")
    end

    it 'falls back to the built-in default when the configured file is missing' do
      harness = build_harness(system_file: File.join(workdir, 'does_not_exist.txt'))

      expect(harness.send(:read_system_prompt))
        .to eq(File.read(Harness::DEFAULT_SYSTEM_PROMPT_FILE))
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
      harness = build_harness
      prompt  = harness.session.system_prompt

      expect(prompt.valid_encoding?).to be(true)
      expect(prompt).to include('## Project-Specific Rules')
      # Asserted ON BYTES (the #318 rule): the undecodable one is the replacement.
      expect(prompt).to include('rule caf? keep 90 cols')
    end

    it 'names what it replaced, so the repair is not silent' do
      damaged_rules(workdir)
      harness = build_harness

      expect(harness.rules_repair_note)
        .to eq('1 invalid byte replaced - harness.md is not valid UTF-8')
    end

    it 'reports no repair for a clean harness.md' do
      File.write(File.join(workdir, 'harness.md'), "rule keep 90 cols\n")
      harness = build_harness

      expect(harness.rules_repair_note).to be_nil
      expect(harness.session.system_prompt).to include('rule keep 90 cols')
    end

    # The mid-session shape the issue calls WORSE: the file goes bad while the run
    # is live, so the failure surfaced on the NEXT prompt (run_prompt calls
    # check_rules_reload). utime keeps the mtime change deterministic.
    it 'survives a harness.md that turned invalid mid-session (reload path)' do
      File.write(File.join(workdir, 'harness.md'), "rule one\n")
      harness = build_harness
      damaged_rules(workdir)
      past = Time.now - 120
      File.utime(past, past, File.join(workdir, 'harness.md'))

      expect { harness.session_manager.check_rules_reload }.not_to raise_error
      expect(harness.session.system_prompt.valid_encoding?).to be(true)
      expect(harness.session.system_prompt).to include('rule caf? keep 90 cols')
      expect(harness.rules_repair_note).to include('1 invalid byte')
    end
  end

  # issue #601: the working directory used to ride in EVERY user turn. It now
  # lives in the system message - the one channel sent exactly once, rebuilt on a
  # rules re-read and a resume, and kept through compaction.
  describe '#build_system_prompt working directory (issue #601)' do
    it 'states the run working directory once in the system message' do
      harness = build_harness
      prompt  = harness.session.system_prompt

      expect(prompt).to include("## Working Directory\n\n#{workdir}")
      expect(prompt.scan('## Working Directory').size).to eq(1)
    end

    it 'keeps the working directory alongside the project rules when harness.md exists' do
      File.write(File.join(workdir, 'harness.md'), "rule keep 90 cols\n")
      harness = build_harness
      prompt  = harness.session.system_prompt

      expect(prompt).to include("## Working Directory\n\n#{workdir}")
      expect(prompt).to include('## Project-Specific Rules')
      # Stated once even with the rules tail appended.
      expect(prompt.scan('## Working Directory').size).to eq(1)
    end
  end

  # issue #705: the verbose prompt dump used to write the whole system prompt to
  # harness.log every turn. It now logs this manifest - each section's size plus
  # the working directory - so the log shows WHICH prompt/rules loaded without a
  # constant multi-KB body that buries it.
  describe '#system_prompt_manifest (issue #705)' do
    it 'reports the working directory and each section size, not the body' do
      sys = File.join(workdir, 'sys.txt')
      File.write(sys, 'A' * 100)
      File.write(File.join(workdir, 'harness.md'), 'B' * 250)
      harness = build_harness(system_file: sys)

      manifest = harness.system_prompt_manifest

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
      harness = build_harness(system_file: sys)

      expect(harness.system_prompt_manifest).to include('harness.md 0ch')
    end
  end

  describe '#format_elapsed (issue #226)' do
    it 'returns seconds with 2dp when under 60s' do
      expect(build_harness.format_elapsed(42.37)).to eq('42.37s')
    end

    it 'returns a bare integer seconds value' do
      expect(build_harness.format_elapsed(5)).to eq('5.0s')
    end

    it 'returns minutes + seconds (comma decimal) at 60s and above' do
      expect(build_harness.format_elapsed(60.0)).to eq('1m 00,00s')
    end

    it 'handles the canonical 5099.17s from issue #226' do
      expect(build_harness.format_elapsed(5099.17)).to eq('84m 59,17s')
    end

    it 'rounds the sub-minute remainder to 2dp' do
      expect(build_harness.format_elapsed(61.004)).to eq('1m 01,00s')
    end
  end

  describe 'max_tool_iterations resolved in SystemSettings (issue #226)' do
    it 'defaults to 200 when the option is not set' do
      expect(build_harness.settings.max_tool_iterations).to eq(200)
    end

    it 'reads from options when set' do
      expect(build_harness(max_tool_iterations: 50).settings.max_tool_iterations).to eq(50)
    end

    it 'raises ToolLoopError once the configurable limit is exceeded' do
      # The scripted client plays endless tool rounds; with a limit of 2 the
      # loop is aborted before the third iteration.
      rounds = [
        { content: nil, tool_calls: [{ id: 'c1', function: { name: 'test.echo', arguments: '{"text":"a"}' } }] },
        { content: nil, tool_calls: [{ id: 'c2', function: { name: 'test.echo', arguments: '{"text":"b"}' } }] },
        { content: nil, tool_calls: [{ id: 'c3', function: { name: 'test.echo', arguments: '{"text":"c"}' } }] }
      ]
      harness = build_harness_with_responses(rounds, max_tool_iterations: 2)

      expect { harness.call_llm }.to raise_error(ToolLoopError, /exceeded max tool iterations \(2\)/)
    end
  end

  # issue #303: the rendered-output palette is resolved once, at construction,
  # so the drain loop never re-resolves a name per line.
end

