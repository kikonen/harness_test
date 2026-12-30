# frozen_string_literal: true

require 'spec_helper'
require 'config_resolver'
require 'harness_config'

# ConfigResolver merges the config file and the selected model profile over
# the opts hash CLIOptions parsed: precedence CLI flag > config > built-in.
# These specs build the HarnessConfig entity directly - no file, no ARGV -
# so they pin the resolution logic itself; the end-to-end ARGV path stays
# covered in cli_options_spec.
RSpec.describe ConfigResolver do
  def resolve(config, opts)
    ConfigResolver.new(config).resolve(opts)
  end

  let(:model_entry) do
    { id: 'test-model', url: 'http://host.test/v1', model: 'test-model' }
  end
  let(:config) { HarnessConfig.new(models: [model_entry]) }

  describe 'the opts hash' do
    it 'is mutated in place and returned' do
      opts = { model: 'test-model' }
      expect(resolve(config, opts)).to be(opts)
    end
  end

  describe 'profile tracking' do
    it 'exposes the configured profiles and the config default' do
      opts = resolve(config, { model: 'test-model' })
      expect(opts[:model_profiles].map(&:id)).to eq(['test-model'])
      expect(opts[:default_profile_id]).to be_nil
    end

    it 'tracks an explicit selection that is not the default' do
      cfg = HarnessConfig.new(
        models: [model_entry,
                 { id: 'other', url: 'http://host.test/v1', model: 'other' }],
        default_profile_id: 'test-model'
      )
      opts = resolve(cfg, { model: 'other' })
      expect(opts[:active_profile_id]).to eq('other')
    end

    it 'leaves the selection nil when the config default is what is used' do
      cfg = HarnessConfig.new(models: [model_entry], default_profile_id: 'test-model')
      opts = resolve(cfg, {})
      expect(opts[:active_profile_id]).to be_nil
    end

    it 'skips profile resolution for --list-sessions' do
      opts = resolve(config, { list_sessions: true })
      expect(opts[:active_profile_id]).to be_nil
    end
  end

  describe 'CLI flag precedence' do
    it 'keeps the --system-file value over the config one' do
      cfg = HarnessConfig.new(models: [model_entry], system_prompt_file: 'cfg.txt')
      opts = resolve(cfg, { model: 'test-model', system_file: 'cli.txt' })
      expect(opts[:system_file]).to eq('cli.txt')
    end

    it 'fills system_file from the config when the flag is absent' do
      cfg = HarnessConfig.new(models: [model_entry], system_prompt_file: 'cfg.txt')
      opts = resolve(cfg, { model: 'test-model' })
      expect(opts[:system_file]).to eq('cfg.txt')
    end

    it 'does not overwrite a --markdown true with a config that says nothing' do
      opts = resolve(config, { model: 'test-model', markdown: true })
      expect(opts[:markdown]).to be(true)
    end

    it 'reads the config markdown when the flag is absent' do
      cfg = HarnessConfig.new(models: [model_entry], markdown: true)
      opts = resolve(cfg, { model: 'test-model' })
      expect(opts[:markdown]).to be(true)
    end

    it 'keeps the --output-palette value over the config one' do
      cfg = HarnessConfig.new(models: [model_entry], output_palette: 'basic16')
      opts = resolve(cfg, { model: 'test-model', output_palette: 'default' })
      expect(opts[:output_palette]).to eq('default')
    end

    it 'fills output_palette from the config when the flag is absent' do
      cfg = HarnessConfig.new(models: [model_entry], output_palette: 'basic16')
      opts = resolve(cfg, { model: 'test-model' })
      expect(opts[:output_palette]).to eq('basic16')
    end
  end

  describe 'streaming precedence' do
    it 'the profile streaming key wins over the config' do
      cfg = HarnessConfig.new(models: [model_entry.merge(streaming: false)],
                              streaming: true)
      opts = resolve(cfg, { model: 'test-model' })
      expect(opts[:stream]).to be(false)
    end

    it 'the config decides when the profile says nothing' do
      cfg = HarnessConfig.new(models: [model_entry], streaming: true)
      opts = resolve(cfg, { model: 'test-model' })
      expect(opts[:stream]).to be(true)
    end

    it 'stays off when neither the profile nor the config says anything' do
      opts = resolve(config, { model: 'test-model' })
      expect(opts[:stream]).to be(false)
    end
  end

  describe 'auto_save' do
    it 'is on by default' do
      opts = resolve(config, { model: 'test-model' })
      expect(opts[:auto_save]).to be(true)
    end

    it 'is off when --no-auto-save was given' do
      opts = resolve(config, { model: 'test-model', no_auto_save: true })
      expect(opts[:auto_save]).to be(false)
    end

    it 'is off when the config says false' do
      cfg = HarnessConfig.new(models: [model_entry], auto_save: false)
      opts = resolve(cfg, { model: 'test-model' })
      expect(opts[:auto_save]).to be(false)
    end
  end

  describe 'validation' do
    it 'raises when no profile is configured for a conversation run' do
      expect { resolve(HarnessConfig.new({}), { model: nil }) }
        .to raise_error(EngineError, /no model profiles configured/)
    end

    it 'does not require a profile for --list-sessions' do
      opts = resolve(HarnessConfig.new({}), { list_sessions: true })
      expect(opts[:list_sessions]).to be(true)
    end

    it 'does not require a profile for --delete-session' do
      opts = resolve(HarnessConfig.new({}), { delete_session: 'abc' })
      expect(opts[:delete_session]).to eq('abc')
    end

    it 'raises on an unknown palette even for --list-sessions' do
      expect {
        resolve(HarnessConfig.new({}),
                { list_sessions: true, output_palette: 'nope' })
      }.to raise_error(EngineError, /unknown output palette/)
    end
  end

  # The environment is machine-wide state: stubbed here so the precedence
  # pin does not depend on what EDITOR / VISUAL happen to be on this box.
  describe 'editor precedence' do
    before do
      allow(ENV).to receive(:[]).and_return(nil)
    end

    it 'the --editor-cli flag wins over the config' do
      cfg = HarnessConfig.new(models: [model_entry], editor: 'cfg-editor')
      opts = resolve(cfg, { model: 'test-model', editor_cli: 'cli-editor' })
      expect(opts[:editor]).to eq('cli-editor')
    end

    it 'the config editor wins over the environment' do
      cfg = HarnessConfig.new(models: [model_entry], editor: 'cfg-editor')
      opts = resolve(cfg, { model: 'test-model' })
      expect(opts[:editor]).to eq('cfg-editor')
    end

    it 'is nil when neither the flag nor the config nor the env gives one' do
      opts = resolve(config, { model: 'test-model' })
      expect(opts[:editor]).to be_nil
    end
  end
end
