# frozen_string_literal: true

require 'spec_helper'
require 'system_prompt_builder'
require 'tmpdir'
require 'fileutils'

# SystemPromptBuilder (#588): the system message a job is built from. These
# specs drive the builder directly - a settings stand-in, a real temp workdir -
# and pin the read-level behaviour (issues #223/#341); the engine-level shape
# (the prompt reaching the session chain, the rules reload path) stays in
# spec/lib/turn_engine/turn_engine_system_prompt_spec.rb.
RSpec.describe SystemPromptBuilder do
  let(:logger) { Logger.new(File::NULL) }
  let(:workdir) { Dir.mktmpdir('prompt-builder') }
  after { FileUtils.remove_entry(workdir) if File.directory?(workdir) }

  def builder(system_file: nil, role_note: nil)
    settings = double("settings", system_file:)
    described_class.new(settings:, workdir:, logger:, role_note:)
  end

  describe '#read_system_prompt (issue #223)' do
    it 'reads the built-in default file when no system_file option is set' do
      expect(builder.send(:read_system_prompt))
        .to eq(File.read(described_class::DEFAULT_SYSTEM_PROMPT_FILE))
    end

    # issue #342: a prompt file is the first message of every chain, so it is a
    # read boundary; the unnormalized string would raise in JSON.generate.
    it 'normalizes a configured system_file whose bytes are not valid UTF-8' do
      path = File.join(workdir, 'sys.txt')
      File.binwrite(path, "You are a caf\xe9 helper\n")

      expect(builder(system_file: path).send(:read_system_prompt).valid_encoding?)
        .to be(true)
    end

    it 'reads the configured system_file when it exists' do
      path = File.join(workdir, 'my_prompt.txt')
      File.write(path, "custom prompt #{path}")

      expect(builder(system_file: path).send(:read_system_prompt))
        .to eq("custom prompt #{path}")
    end

    it 'falls back to the built-in default when the configured file is missing' do
      missing = File.join(workdir, 'does_not_exist.txt')

      expect(builder(system_file: missing).send(:read_system_prompt))
        .to eq(File.read(described_class::DEFAULT_SYSTEM_PROMPT_FILE))
    end
  end

  describe '#build' do
    it 'states the run working directory once' do
      prompt = builder.build

      expect(prompt).to include("## Working Directory\n\n#{workdir}")
      expect(prompt.scan('## Working Directory').size).to eq(1)
    end

    it 'appends the project rules tail when harness.md exists' do
      File.write(File.join(workdir, 'harness.md'), "rule keep 90 cols\n")

      prompt = builder.build

      expect(prompt).to include('## Project-Specific Rules')
      expect(prompt).to include('rule keep 90 cols')
    end

    it 'omits the rules tail when harness.md is absent' do
      expect(builder.build).not_to include('## Project-Specific Rules')
    end

    it 'omits the rules tail when harness.md normalizes to empty' do
      File.write(File.join(workdir, 'harness.md'), "   \n\t\n")

      prompt_builder = builder
      prompt = prompt_builder.build

      expect(prompt).not_to include('## Project-Specific Rules')
      expect(prompt_builder.manifest).to include('harness.md 0ch')
    end

    it 'appends the role note last, after the sections that contradict it' do
      prompt = builder(role_note: 'You are a sub-agent.').build

      expect(prompt).to end_with("You are a sub-agent.")
      expect(prompt.index('## Working Directory'))
        .to be < prompt.index('You are a sub-agent.')
    end

    it 'leaves the prompt unchanged for a blank role note' do
      expect(builder(role_note: '   ').build).to eq(builder.build)
    end
  end

  describe 'rules_repair_note (issue #341)' do
    it 'names what it replaced when harness.md carries an invalid byte' do
      File.binwrite(File.join(workdir, 'harness.md'), "rule caf\xe9 keep\n")
      prompt_builder = builder
      prompt = prompt_builder.build

      expect(prompt_builder.rules_repair_note)
        .to eq('1 invalid byte replaced - harness.md is not valid UTF-8')
      expect(prompt.valid_encoding?).to be(true)
      expect(prompt).to include('rule caf? keep')
    end

    it 'reports no repair for a clean harness.md' do
      File.write(File.join(workdir, 'harness.md'), "rule keep 90 cols\n")
      prompt_builder = builder
      prompt_builder.build

      expect(prompt_builder.rules_repair_note).to be_nil
    end

    it 'reports no repair when harness.md is absent' do
      prompt_builder = builder
      prompt_builder.build

      expect(prompt_builder.rules_repair_note).to be_nil
    end
  end

  describe '#manifest (issue #705)' do
    it 'reports each section size plus the working directory, not the body' do
      sys = File.join(workdir, 'sys.txt')
      File.write(sys, 'A' * 100)
      File.write(File.join(workdir, 'harness.md'), 'B' * 250)
      prompt_builder = builder(system_file: sys)
      prompt_builder.build

      manifest = prompt_builder.manifest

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
      prompt_builder = builder(system_file: sys)
      prompt_builder.build

      expect(prompt_builder.manifest).to include('harness.md 0ch')
    end

    it 'counts the role note section when one is supplied' do
      prompt_builder = builder(role_note: 'x' * 30)
      prompt_builder.build

      expect(prompt_builder.manifest).to include('role note 30ch')
    end

    it 'is nil until the first build' do
      expect(builder.manifest).to be_nil
    end
  end
end
