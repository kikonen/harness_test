# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'cli_options'

# CLIOptions resolves the run's options from ARGV + the config file. These
# specs run it directly (with -c, so no user-home config is touched) because
# they are about option resolution, not the CLI run itself.
RSpec.describe CLIOptions do
  let(:workdir) { Dir.mktmpdir }

  def resolve(argv)
    original = ARGV.dup
    ARGV.replace(argv)
    CLIOptions.parse
  ensure
    ARGV.replace(original)
  end

  def write_config(name, body)
    path = File.join(workdir, name)
    File.write(path, body)
    path
  end

  # issue #33: web.fetch may not reach a private address unless the USER asked
  # for it, and the only way to ask is the config key - so option resolution is
  # what carries it.
  describe 'web.fetch private-address key (issue #33)' do
    it 'is off when the config says nothing' do
      opts = resolve(['-m', 'test-model', '-d', workdir,
                      '-c', write_config('fetch-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n")])
      expect(opts[:web_fetch_allow_private]).to be(false)
    end

    it 'is on when the config asks for it' do
      path = write_config('fetch-config.yml',
                          "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\nweb_fetch_allow_private: true\n")
      opts = resolve(['-m', 'test-model', '-d', workdir, '-c', path])
      expect(opts[:web_fetch_allow_private]).to be(true)
    end
  end

  # issue #389: command_safety_auto_approve as one enum key; resolution splits
  # it into the two option halves CommandRunner consults. Off unless the config
  # asks.
  describe 'command_safety_auto_approve enum (issue #389)' do
    def resolve_config(body)
      resolve(['-m', 'test-model', '-d', workdir,
               '-c', write_config('dl-config.yml', body)])
    end

    it 'is off when the config says nothing' do
      opts = resolve_config("models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n")
      expect(opts[:command_safety_denylist_safe_approve]).to be(false)
    end

    it 'is on when the config asks for it' do
      opts = resolve_config("models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\ncommand_safety_denylist_safe_approve: true\n")
      expect(opts[:command_safety_denylist_safe_approve]).to be(true)
    end

    it "maps the enum mode 'denylist' onto the two halves" do
      opts = resolve_config("models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\ncommand_safety_auto_approve: denylist\n")
      expect(opts[:command_safety_auto_approve]).to be(false)
      expect(opts[:command_safety_denylist_safe_approve]).to be(true)
    end

    it "maps 'safe_denylist' onto both halves" do
      opts = resolve_config("models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\ncommand_safety_auto_approve: safe_denylist\n")
      expect(opts[:command_safety_auto_approve]).to be(true)
      expect(opts[:command_safety_denylist_safe_approve]).to be(true)
    end
  end

  # issue #106: the markdown table-width basis. --markdown-width N > config
  # 'markdown_max_width' > nil (the renderer's default, 80% of the terminal).
  describe 'markdown_max_width (issue #106)' do
    it 'is nil when neither the flag nor the config gives one' do
      opts = resolve(['-m', 'test-model', '-d', workdir,
                      '-c', write_config('md-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n")])
      expect(opts[:markdown_max_width]).to be_nil
    end

    it 'reads the config key' do
      path = write_config('md-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\nmarkdown_max_width: 120\n")
      opts = resolve(['-m', 'test-model', '-d', workdir, '-c', path])
      expect(opts[:markdown_max_width]).to eq(120)
    end

    it 'the flag overrides the config key' do
      path = write_config('md-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\nmarkdown_max_width: 120\n")
      opts = resolve(['-m', 'test-model', '-d', workdir, '-c', path,
                      '--markdown-width', '90'])
      expect(opts[:markdown_max_width]).to eq(90)
    end

    # A percentage is accepted as RAW data (the only form a sink with no column
    # count of its own can lay out from), so it is stored as written.
    it 'accepts a percentage as the raw basis' do
      opts = resolve(['-m', 'test-model', '-d', workdir,
                      '-c', write_config('md-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n"),
                      '--markdown-width', '85%'])
      expect(opts[:markdown_max_width]).to eq('85%')
    end

    it 'a non-integer --markdown-width is a CLI error, not a silent nil' do
      expect {
        resolve(['-m', 'test-model', '-d', workdir,
                 '-c', write_config('md-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n"),
                 '--markdown-width', 'wide'])
      }.to raise_error(TurnEngineError, /--markdown-width needs a column count or a percentage/)
    end
  end

  # Standing constraint (issue #106): markdown rendering stays default OFF. The
  # config level is pinned in harness_config_spec; this pins the resolution
  # path - with no --markdown flag and no config key, a run renders plain.
  describe 'markdown stays default off (issue #106)' do
    it 'is off when neither the flag nor the config asks for it' do
      path = write_config('md-off.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n")
      opts = resolve(['-m', 'test-model', '-d', workdir, '-c', path])
      expect(opts[:markdown]).to be(false)
    end
  end

  # issue #48: external MCP servers are config-only (no CLI flag - a server is
  # a declared, persistent setup, not a one-run toggle). An empty list means
  # the MCP code path never runs.
  describe 'mcp_servers (issue #48)' do
    it 'is empty when the config says nothing (no MCP code path runs)' do
      opts = resolve(['-m', 'test-model', '-d', workdir,
                      '-c', write_config('mcp-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n")])
      expect(opts[:mcp_servers]).to eq([])
    end

    it 'carries the normalized entries from the config' do
      path = write_config('mcp-config.yml', <<~YAML)
        models:
          - id: test-model
            url: http://host.test/v1
            model: test-model
        mcp_servers:
          - name: fs
            command: ruby
            args: ["srv.rb"]
      YAML
      opts = resolve(['-m', 'test-model', '-d', workdir, '-c', path])
      expect(opts[:mcp_servers]).to eq(
        [{ name: 'fs', enabled: true, command: 'ruby', args: ['srv.rb'], env: {} }]
      )
    end
  end

  # issue #385: dirs the YOLO posture never auto-covers. Config-only. nil (key
  # absent) means FileList applies its default (local/); an explicit list is
  # carried through to build_file_list.
  describe 'protected_dirs (issue #385)' do
    it 'is nil when the config says nothing (FileList applies its default)' do
      opts = resolve(['-m', 'test-model', '-d', workdir,
                      '-c', write_config('prot-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n")])
      expect(opts[:protected_dirs]).to be_nil
    end

    it 'carries the configured list' do
      path = write_config('prot-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\nprotected_dirs: [secrets, private]\n")
      opts = resolve(['-m', 'test-model', '-d', workdir, '-c', path])
      expect(opts[:protected_dirs]).to eq(%w[secrets private])
    end
  end

  # issue #384: the standing grant on the working directory (config-only, no
  # CLI flag - a run that starts with no file consent must not be reachable by
  # a mistyped flag). The default is ON, so a config that says nothing still
  # carries true.
  describe 'grant_workdir (issue #384)' do
    it 'is true when the config says nothing' do
      opts = resolve(['-m', 'test-model', '-d', workdir,
                      '-c', write_config('gw-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n")])
      expect(opts[:grant_workdir]).to be(true)
    end

    it 'carries an explicit false (the opt-out)' do
      path = write_config('gw-config.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\ngrant_workdir: false\n")
      opts = resolve(['-m', 'test-model', '-d', workdir, '-c', path])
      expect(opts[:grant_workdir]).to be(false)
    end

    it 'has no CLI flag (it is a persistent project property, not a run toggle)' do
      expect { resolve(['-m', 'test-model', '-d', workdir, '--grant-workdir']) }
        .to raise_error(OptionParser::InvalidOption)
    end
  end

  # issue #458: how many OutputBuffer entries a resumed run redraws at startup.
  # Config-only (no CLI flag). nil (key absent) = TurnEngine' built-in default;
  # 0 is carried as 0 (an explicit disable), distinct from nil.
  describe 'resume.replay_entries (issue #458)' do
    def resolve_config(body)
      resolve(['-m', 'test-model', '-d', workdir,
               '-c', write_config('resume-config.yml', body)])
    end

    it 'is nil when the config says nothing (TurnEngine applies its default)' do
      opts = resolve_config("models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n")
      expect(opts[:resume_replay_entries]).to be_nil
    end

    it 'carries the configured count' do
      opts = resolve_config("models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\nresume:\n  replay_entries: 12\n")
      expect(opts[:resume_replay_entries]).to eq(12)
    end

    it 'carries 0 as 0 (the disable), not as nil' do
      opts = resolve_config("models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\nresume:\n  replay_entries: 0\n")
      expect(opts[:resume_replay_entries]).to eq(0)
    end

    it 'has no CLI flag (it is a display preference, not a run toggle)' do
      expect { resolve(['-m', 'test-model', '-d', workdir, '--resume-replay-entries', '5']) }
        .to raise_error(OptionParser::InvalidOption)
    end
  end

  # issue #553: the on/off gate for the startup replay, resolved from
  # resume.replay_on_startup. Default true; only an explicit false turns it off.
  describe 'resume.replay_on_startup (issue #553)' do
    def resolve_config(body)
      resolve(['-m', 'test-model', '-d', workdir,
               '-c', write_config('resume-config.yml', body)])
    end

    it 'is true when the config says nothing' do
      opts = resolve_config("models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n")
      expect(opts[:resume_replay_on_startup]).to be(true)
    end

    it 'carries an explicit false' do
      opts = resolve_config("models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\nresume:\n  replay_on_startup: false\n")
      expect(opts[:resume_replay_on_startup]).to be(false)
    end
  end

  describe 'model requirement' do
    it 'raises when neither -m nor a default model is set (and not listing)' do
      expect {
        resolve(['-m', 'ghost', '-d', workdir, '-c', write_config('no-model.yml', "default_profile_id: \n")])
      }.to raise_error(TurnEngineError, /no model profiles configured/)
    end

    it 'does not require a model for --list-sessions' do
      opts = resolve(['--list-sessions', '-d', workdir,
                      '-c', write_config('list.yml', "models:
  - id: test-model
    url: http://host.test/v1
    model: test-model\n")])
      expect(opts[:list_sessions]).to be_truthy
    end
  end

  # issue #279: --delete-session is a one-shot action on a saved session, so it
  # needs no model and reaches the CLI as opts[:delete_session].
  describe '--delete-session (issue #279)' do
    it 'records the id and does not require a model' do
      opts = resolve(['--delete-session', 'f7931611', '-d', workdir,
                      '-c', write_config('del.yml', "default_profile_id: \n")])
      expect(opts[:delete_session]).to eq('f7931611')
    end

    it 'does not resolve a model profile when set' do
      path  = write_config('models.yml',
        "models:\n  - name: a\n    url: http://host.test/v1\n    model: a-model\n")
      opts  = resolve(['--delete-session', 'id1', '-d', workdir, '-c', path])
      expect(opts[:delete_session]).to eq('id1')
      expect(opts[:active_profile_id]).to be_nil
    end
  end

  # The launcher hands the relaunch handoff file over on argv (issue #695, #727):
  # the previous run's reason and note are read from that file by the run the
  # launcher re-enters. Nothing about a restart rides the environment any more -
  # a run's children inherit ENV, and a nested harness must never read this
  # run's note nor write into the outer launcher's file.
  describe '--relaunch-file (issue #727)' do
    it 'reaches the CLI as opts[:relaunch_file]' do
      handoff = File.join(workdir, 'relaunch-handoff')
      config  = write_config('models.yml',
        "models:\n  - name: a\n    url: http://host.test/v1\n    model: a-model\n")

      opts = resolve(['-m', 'a', '-d', workdir, '-c', config,
                      '--relaunch-file', handoff])

      expect(opts[:relaunch_file]).to eq(handoff)
    end
  end
end
