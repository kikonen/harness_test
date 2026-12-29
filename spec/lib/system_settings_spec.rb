# frozen_string_literal: true

require 'spec_helper'
require 'system_settings'

RSpec.describe SystemSettings do
  def build(options = {})
    described_class.from_options(options)
  end

  # Servers a client published over ACP (session/new mcpServers) join the
  # declared list the registry reads at build time; the owner's config wins a
  # name collision.
  describe '#add_mcp_servers' do
    let(:fs)     { { name: 'fs', command: '/bin/fs', args: [], env: {} } }
    let(:remote) { { name: 'remote', command: '/bin/remote', args: [], env: {} } }
    let(:dup)    { { name: 'fs', command: '/other', args: [], env: {} } }

    it 'appends new servers and dedupes by name, config winning' do
      s = build(mcp_servers: [fs])

      accepted = s.add_mcp_servers([dup, remote])

      expect(accepted).to eq([remote])
      expect(s.mcp_servers).to eq([fs, remote])
    end

    it 'starts the declared list when nothing is configured' do
      s = build

      expect(s.add_mcp_servers([remote])).to eq([remote])
      expect(s.mcp_servers).to eq([remote])
    end

    it 'accepts an empty or missing list' do
      s = build

      expect(s.add_mcp_servers([])).to eq([])
      expect(s.add_mcp_servers(nil)).to eq([])
      expect(s.mcp_servers).to eq([])
    end
  end

  describe 'posture defaults (no options)' do
    it 'starts every posture at the conservative default' do
      s = build

      expect(s.yolo?).to be(false)
      expect(s.stream?).to be(false)
      expect(s.markdown?).to be(false)
      expect(s.command_safety_auto_approve).to be(false)
      expect(s.denylist_safe_approve?).to be(false)
      expect(s.output_palette.name).to eq('default')
    end

    it 'coerces truthy junk to OFF (only a literal true is ON)' do
      s = build(yolo: 'yes', stream: 1, markdown: 'true')

      expect(s.yolo?).to be(false)
      expect(s.stream?).to be(false)
      expect(s.markdown?).to be(false)
    end
  end

  # issue #553: the startup-replay gate. Default ON; only an explicit false
  # turns the automatic redraw off (a hand-built hash gets the same default).
  describe '#resume_replay_on_startup? (issue #553)' do
    it 'defaults to true when the key is absent' do
      expect(build.resume_replay_on_startup?).to be(true)
      expect(build(resume_replay_on_startup: nil).resume_replay_on_startup?).to be(true)
    end

    it 'honours an explicit false' do
      expect(build(resume_replay_on_startup: false).resume_replay_on_startup?).to be(false)
    end

    it 'honours an explicit true' do
      expect(build(resume_replay_on_startup: true).resume_replay_on_startup?).to be(true)
    end
  end

  describe 'output_palette (issue #303)' do
    it 'resolves a configured name to that palette' do
      expect(build(output_palette: 'basic16').output_palette.name).to eq('basic16')
      expect(build(output_palette: 'none').output_palette.name).to eq('none')
    end

    it 'rejects an unknown name at resolution' do
      expect { build(output_palette: 'crayola') }
        .to raise_error(TurnEngineError, /unknown output palette/)
    end

    it 'validates every write route through the same name check' do
      s = build
      expect { s.output_palette = 'crayola' }
        .to raise_error(TurnEngineError, /unknown output palette/)
      s.output_palette = 'none'
      expect(s.output_palette.name).to eq('none')
    end
  end

  describe 'command consent posture (#221 / #224 / #389)' do
    it 'labels MANUAL with nothing armed' do
      s = build(command_safety_check: true)

      expect(s.command_mode_label).to eq('MANUAL')
      expect(s.command_safety_auto_approve_effective?).to be(false)
    end

    it 'labels AUTO-APPROVE only when the check is on' do
      armed = build(command_safety_check: true, command_safety_auto_approve: true)
      off   = build(command_safety_check: false, command_safety_auto_approve: true)

      expect(armed.command_mode_label).to eq('AUTO-APPROVE')
      expect(armed.command_safety_auto_approve_effective?).to be(true)
      expect(off.command_mode_label).to eq('MANUAL')
      expect(off.command_safety_auto_approve_effective?).to be(false)
    end

    it 'YOLO wins over AUTO-APPROVE / MANUAL in the label' do
      s = build(command_safety_check: true, command_safety_auto_approve: true, yolo: true)

      expect(s.command_mode_label).to eq('YOLO')
    end

    it 'coerces the auto-approve setter to a boolean' do
      s = build
      s.command_safety_auto_approve = 'yes'
      expect(s.command_safety_auto_approve).to be(false)
      s.command_safety_auto_approve = true
      expect(s.command_safety_auto_approve).to be(true)
    end

    it 'carries the denylist-safe override as config-only state (#389)' do
      expect(build(denylist: true).denylist_safe_approve?).to be(false)
      s = build(command_safety_denylist_safe_approve: true)
      expect(s.denylist_safe_approve?).to be(true)
      # The override is NOT a third posture: it never changes the mode label.
      expect(s.command_mode_label).to eq('MANUAL')
    end
  end

  describe 'toggles return the new mode label' do
    it 'toggle_yolo flips and reports YOLO ON / OFF' do
      s = build

      expect(s.toggle_yolo).to eq('YOLO ON')
      expect(s.yolo?).to be(true)
      expect(s.toggle_yolo).to eq('YOLO OFF')
      expect(s.yolo?).to be(false)
    end

    it 'toggle_stream reports the badge only when ON, nil when OFF' do
      s = build

      expect(s.toggle_stream).to eq('STREAM')
      expect(s.stream_mode_label).to eq('STREAM')
      expect(s.toggle_stream).to be_nil
      expect(s.stream_mode_label).to be_nil
    end

    it 'toggle_markdown reports MARKDOWN ON / OFF (no badge posture)' do
      s = build

      expect(s.toggle_markdown).to eq('MARKDOWN ON')
      expect(s.markdown?).to be(true)
      expect(s.toggle_markdown).to eq('MARKDOWN OFF')
      expect(s.markdown?).to be(false)
    end

  end

  # Invariant #221: a resumed run's session-persisted postures win over the
  # config they were resolved from, and a key the session never carried keeps
  # its config value. The config-only flags are never touched by a resume.
  describe '#restore_persisted (resume precedence #221)' do
    it 'applies the saved postures over the resolved config' do
      s = build(yolo: false, stream: false, markdown: false, output_palette: 'default')
      s.restore_persisted({ yolo: true, stream: true, markdown: true, output_palette: 'none' })

      expect(s.yolo?).to be(true)
      expect(s.stream?).to be(true)
      expect(s.markdown?).to be(true)
      expect(s.output_palette.name).to eq('none')
    end

    it 'leaves a posture the session does not carry at its config value' do
      s = build(yolo: true, output_palette: 'basic16')
      # A session saved before markdown/palette existed has no key at all.
      s.restore_persisted({})

      expect(s.yolo?).to be(true)
      expect(s.output_palette.name).to eq('basic16')
    end

    it 'falls back to the default for a stored palette name this build lacks' do
      s = build(output_palette: 'default')
      s.restore_persisted({ output_palette: 'crayola' })

      expect(s.output_palette.name).to eq('default')
    end

    it 'never touches the config-only flags (auto-approve, denylist)' do
      s = build(command_safety_auto_approve: true,
                command_safety_denylist_safe_approve: true)
      s.restore_persisted({ command_safety_auto_approve: false })

      expect(s.command_safety_auto_approve).to be(true)
      expect(s.denylist_safe_approve?).to be(true)
    end
  end

  # issue #784: the reasoning display posture - a COUNT, not a switch. nil is
  # no cap (the default), 0 shows none, an Integer is the ceiling on one entry.
  describe '#reasoning_lines (issue #784)' do
    it 'defaults to nil - no cap, reasoning drawn in full' do
      expect(build.reasoning_lines).to be_nil
    end

    it 'reads a configured count from the options' do
      expect(build(reasoning_lines: 12).reasoning_lines).to eq(12)
    end

    it 'the writer floors a count at zero and keeps nil as nil' do
      s = build

      s.reasoning_lines = 0
      expect(s.reasoning_lines).to eq(0)

      s.reasoning_lines = -3
      expect(s.reasoning_lines).to eq(0)

      s.reasoning_lines = '8'
      expect(s.reasoning_lines).to eq(8)

      s.reasoning_lines = nil
      expect(s.reasoning_lines).to be_nil
    end

    it 'restore_persisted applies the saved cap over the config' do
      s = build(reasoning_lines: nil)
      s.restore_persisted({ reasoning_lines: 6 })

      expect(s.reasoning_lines).to eq(6)
    end

    it 'a saved nil (reasoning ON) wins over a configured cap' do
      s = build(reasoning_lines: 10)
      s.restore_persisted({ reasoning_lines: nil })

      expect(s.reasoning_lines).to be_nil
    end

    it 'leaves the config cap when the session carries no key' do
      s = build(reasoning_lines: 20)
      s.restore_persisted({})

      expect(s.reasoning_lines).to eq(20)
    end
  end

  # The static model catalogue now lives here (#286): it is fixed config, but
  # read live off the shared @options so a profile switch that touches options
  # after construction is still seen (no stale snapshot).
  describe 'model catalogue (static config, issue #286)' do
    it 'is empty when no profiles are configured' do
      s = build

      expect(s.model_profiles).to eq([])
      expect(s.default_profile_id).to be_nil
      expect(s.find_profile('anything')).to be_nil
    end

    # A profile has ONE identity: its name is the model the harness asks for.
    it 'finds a profile by its name' do
      s = build(model_profiles: [{ name: 'local', id: 'local' }], default_profile_id: 'local')

      expect(s.model_profiles.size).to eq(1)
      expect(s.default_profile_id).to eq('local')
      expect(s.find_profile('local')[:name]).to eq('local')
      expect(s.find_profile('qwen')).to be_nil
    end
  end

  # issue #595: the spill window travels the same static-config route as the
  # result byte budget (nil here means "apply the built-in default").
  describe '#output_spill_keep (issue #595)' do
    it 'is nil when the key is absent' do
      expect(build.output_spill_keep).to be_nil
    end

    it 'passes the configured value through' do
      expect(build(output_spill_keep: 20).output_spill_keep).to eq(20)
      expect(build(output_spill_keep: 0).output_spill_keep).to eq(0)
    end
  end

  # issue #520 / #631: the nesting cap travels the same static-config route as the
  # spill window - nil here means "apply JobRegistry::DEFAULT_MAX_SPAWN_DEPTH",
  # which the CLI fills in where it builds the registry.
  describe '#max_spawn_depth (issue #520)' do
    it 'is nil when the key is absent' do
      expect(build.max_spawn_depth).to be_nil
    end

    it 'passes the configured value through' do
      expect(build(max_spawn_depth: 2).max_spawn_depth).to eq(2)
      expect(build(max_spawn_depth: 0).max_spawn_depth).to eq(0)
    end
  end

  # issue #630: the per-type sub-agent model map travels the same static-config route;
  # it defaults to an empty hash so TurnEngineFactory can read it unconditionally.
  describe '#sub_agent_models (issue #630)' do
    it 'is empty when the key is absent' do
      expect(build.sub_agent_models).to eq({})
    end

    it 'passes the configured map through' do
      map = { explore: 'cheap', default: 'main' }
      expect(build(sub_agent_models: map).sub_agent_models).to eq(map)
    end
  end

  # issue #622: the per-type sub-agent round budget travels the same static-config
  # route; it defaults to an empty hash so SubAgent can read it unconditionally and
  # fall to its built-in default per kind.
  describe '#sub_agent_limits (issue #622)' do
    it 'is empty when the key is absent' do
      expect(build.sub_agent_limits).to eq({})
    end

    it 'passes the configured map through' do
      limits = { explore: { max_iterations: 8 }, default: { max_findings: 4000 } }
      expect(build(sub_agent_limits: limits).sub_agent_limits).to eq(limits)
    end
  end

  # issue #714: the per-type sub-agent PARAMETER map travels the same static-config
  # route as 'sub_agent_models' (it is the lighter alternative to naming a second
  # profile); it defaults to an empty hash so TurnEngineFactory can read it
  # unconditionally. Already normalized by HarnessConfig: symbol types, /param keys.
  describe '#sub_agent_params (issue #714)' do
    it 'is empty when the key is absent' do
      expect(build.sub_agent_params).to eq({})
    end

    it 'passes the configured map through' do
      params = { explore: { num_ctx: 32_768 }, default: { reasoning_effort: 'low' } }
      expect(build(sub_agent_params: params).sub_agent_params).to eq(params)
    end
  end

  # issue #622: the master switch travels the same static-config route; a
  # hand-built options hash without the key keeps sub-agents on (the default
  # the config applies too), and only an explicit false turns them off.
  describe '#sub_agents_enabled? (issue #622)' do
    it 'is on when the key is absent' do
      expect(build.sub_agents_enabled?).to be(true)
    end

    it 'is off only for an explicit false' do
      expect(build(sub_agents_enabled: false).sub_agents_enabled?).to be(false)
      expect(build(sub_agents_enabled: true).sub_agents_enabled?).to be(true)
    end
  end

  # issue #695: the harness.restart tool gate + the run-wide request flag.
  describe 'self-relaunch gate and flag (issue #695)' do
    it 'the tool gate is off unless the key is an explicit true' do
      expect(build.restart_tool?).to be false
      expect(build(restart_tool: 'yes').restart_tool?).to be false
      expect(build(restart_tool: true).restart_tool?).to be true
    end

    # issue #794: the run's transport, read off the same CLI options.
    it 'acp? is true only for an explicit true' do
      expect(build.acp?).to be false
      expect(build(acp: 'yes').acp?).to be false
      expect(build(acp: true).acp?).to be true
    end

    it 'the flag starts clear, a request names its reason and note, clear ends it' do
      settings = build
      expect(settings.relaunch_requested?).to be false

      settings.request_relaunch!('merge: git merge --ff-only ...')

      expect(settings.relaunch_requested?).to be true
      expect(settings.relaunch_reason).to eq('merge: git merge --ff-only ...')
      expect(settings.relaunch_note).to be_nil

      settings.request_relaunch!('harness.restart', "continue the rebase")
      expect(settings.relaunch_note).to eq('continue the rebase')

      settings.clear_relaunch!
      expect(settings.relaunch_requested?).to be false
    end
  end

  # issue #611: the compaction-trace window travels the same static-config route
  # as the spill window - nil here means "apply the built-in default", which
  # TurnEngine fills in from CompactArchive::DEFAULT_KEEP.
  describe '#compact_traces_keep (issue #611)' do
    it 'is nil when the key is absent' do
      expect(build.compact_traces_keep).to be_nil
    end

    it 'passes the configured value through' do
      expect(build(compact_traces_keep: 5).compact_traces_keep).to eq(5)
      expect(build(compact_traces_keep: 0).compact_traces_keep).to eq(0)
    end
  end
end
