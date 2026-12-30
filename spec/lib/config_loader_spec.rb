# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'config_loader'

# Config FILE PARSING: discovery, YAML parse, default-template write. The
# machine-wide state these specs touch is isolated per example:
# HARNESS_CONFIG is deleted (and any ambient value restored) and Dir.home is
# stubbed to a tmp dir, so a real user config is never read or written.
RSpec.describe ConfigLoader do
  let(:workdir) { Dir.mktmpdir }
  let(:fake_home) { Dir.mktmpdir }

  around do |example|
    had = ENV.fetch('HARNESS_CONFIG', nil)
    ENV.delete('HARNESS_CONFIG')
    example.run
  ensure
    had.nil? ? ENV.delete('HARNESS_CONFIG') : ENV['HARNESS_CONFIG'] = had
  end

  before { allow(Dir).to receive(:home).and_return(fake_home) }

  def write_config(path, body)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
    path
  end

  def home_config
    File.join(fake_home, '.config', 'harness', 'config.yml')
  end

  describe '.home_config_path' do
    it 'is computed from the current Dir.home' do
      expect(described_class.home_config_path).to eq(home_config)
    end
  end

  # issue #260: the lookup order is -c > $HARNESS_CONFIG > workdir .harness
  # > user home - there is no installation-dir tier.
  describe '.default_paths' do
    it 'lists the workdir config before the home config' do
      expect(described_class.default_paths(workdir))
        .to eq([File.join(workdir, '.harness', 'config.yml'), home_config])
    end

    it 'puts HARNESS_CONFIG first when it is set' do
      path = File.join(workdir, 'env.yml')
      ENV['HARNESS_CONFIG'] = path
      expect(described_class.default_paths(workdir).first).to eq(path)
    end

    it 'drops the workdir entry when no workdir is given' do
      expect(described_class.default_paths(nil)).to eq([home_config])
    end
  end

  describe '.find_file' do
    it 'prefers an explicitly given path when it exists' do
      cli = write_config(File.join(workdir, 'cli.yml'), "markdown: true\n")
      write_config(File.join(workdir, '.harness', 'config.yml'), "yolo: true\n")
      expect(described_class.find_file(cli, workdir)).to eq(cli)
    end

    it 'prefers the explicit path over $HARNESS_CONFIG' do
      cli = write_config(File.join(workdir, 'cli.yml'), "markdown: true\n")
      ENV['HARNESS_CONFIG'] = write_config(File.join(workdir, 'env.yml'), "yolo: true\n")
      expect(described_class.find_file(cli, workdir)).to eq(cli)
    end

    it 'prefers the workdir config over the home config' do
      wd = write_config(File.join(workdir, '.harness', 'config.yml'), "markdown: true\n")
      write_config(home_config, "yolo: true\n")
      expect(described_class.find_file(nil, workdir)).to eq(wd)
    end

    it 'falls back to the first existing default' do
      write_config(home_config, "yolo: true\n")
      expect(described_class.find_file(nil, workdir)).to eq(home_config)
    end

    it 'is nil when no candidate exists' do
      expect(described_class.find_file(nil, workdir)).to be_nil
    end
  end

  describe '.parse' do
    it 'symbolizes keys at every nesting level' do
      path = write_config(File.join(workdir, 'c.yml'), "compact:\n  reserved_tokens: 16384\n")
      expect(described_class.parse(path)).to eq(compact: { reserved_tokens: 16_384 })
    end

    it 'an empty file is an empty hash' do
      path = write_config(File.join(workdir, 'e.yml'), '')
      expect(described_class.parse(path)).to eq({})
    end

    it 'a syntax error raises EngineError naming the path' do
      path = write_config(File.join(workdir, 'bad.yml'), "foo:\n  bar\n baz: qux\n")
      expect { described_class.parse(path) }
        .to raise_error(EngineError, /invalid config file #{Regexp.escape(path)}/)
    end
  end

  describe '.write_default_template' do
    it 'writes the repo template, creating parent directories' do
      target = File.join(workdir, 'nested', 'config.yml')
      expect(described_class.write_default_template(target)).to be(true)
      expect(File.read(target)).to eq(File.read(described_class::TEMPLATE_FILE))
    end
  end

  # The no-overwrite guarantee lives in the CALLER: load writes the template
  # only when find_file found nothing, so an existing config is never touched.
  describe '.load' do
    it 'parses an explicitly given file' do
      path = write_config(File.join(workdir, 'cli.yml'), "markdown: true\n")
      expect(described_class.load(path, workdir)).to eq(markdown: true)
    end

    it 'writes the home template and returns {} when no config exists' do
      expect(described_class.load(nil, nil)).to eq({})
      expect(File.read(home_config)).to eq(File.read(described_class::TEMPLATE_FILE))
    end

    it 'does not auto-create for an explicitly missing -c path' do
      expect(described_class.load(File.join(workdir, 'nope.yml'), workdir)).to eq({})
      expect(File.exist?(home_config)).to be(false)
    end

    it 'parses an existing home config instead of overwriting it' do
      write_config(home_config, "yolo: true\n")
      expect(described_class.load(nil, workdir)).to eq(yolo: true)
      expect(File.read(home_config)).to eq("yolo: true\n")
    end
  end
end
