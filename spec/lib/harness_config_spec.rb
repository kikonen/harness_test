# frozen_string_literal: true

require 'spec_helper'
require 'harness_config'

RSpec.describe HarnessConfig do
  # The template is the repo file config/config.example.yml (issue #215
  # follow-up): no embedded copy in the code to drift from it.
  let(:template) { File.read(described_class::TEMPLATE_FILE) }

  describe '#auto_save_enabled (issue #107)' do
    it 'defaults to true when the key is absent' do
      expect(described_class.new({}).auto_save_enabled).to be(true)
    end

    it 'honours an explicit true' do
      expect(described_class.new(auto_save: true).auto_save_enabled).to be(true)
    end

    it 'honours an explicit false' do
      expect(described_class.new(auto_save: false).auto_save_enabled).to be(false)
    end

    it 'treats non-boolean values as disabled' do
      expect(described_class.new(auto_save: 'no').auto_save_enabled).to be(false)
      expect(described_class.new(auto_save: nil).auto_save_enabled).to be(true)
    end

    it 'includes the auto_save key in the default template' do
      expect(template).to include('auto_save: true')
    end
  end

  describe '#double_enter_submit_enabled (issue #198)' do
    it 'defaults to false when the key is absent (Enter never submits)' do
      expect(described_class.new({}).double_enter_submit_enabled).to be(false)
      expect(described_class.new(double_enter_submit: nil)
                             .double_enter_submit_enabled).to be(false)
    end

    it 'honours an explicit true (opt-in double-Enter submit)' do
      expect(described_class.new(double_enter_submit: true)
                             .double_enter_submit_enabled).to be(true)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('double_enter_submit')
    end
  end

  describe '#compact_reserved_tokens (issue #151)' do
    it 'defaults to nil when the key is absent (built-in default applies)' do
      expect(described_class.new({}).compact_reserved_tokens).to be_nil
    end

    it 'reads the compact.reserved_tokens key' do
      cfg = described_class.new(compact: { reserved_tokens: 16_384 })
      expect(cfg.compact_reserved_tokens).to eq(16_384)
    end

    it 'includes reserved_tokens in the default template' do
      expect(template).to include('reserved_tokens: 8192')
    end
  end

  describe '#compact_traces_keep (issue #611)' do
    it 'defaults to nil when the key is absent (built-in default applies)' do
      expect(described_class.new({}).compact_traces_keep).to be_nil
    end

    it 'reads the compact.traces_keep key' do
      cfg = described_class.new(compact: { traces_keep: 4 })
      expect(cfg.compact_traces_keep).to eq(4)
    end

    it 'includes traces_keep in the default template' do
      expect(template).to include('traces_keep')
    end
  end

  # issue #458: how many OutputBuffer entries a RESUMED run redraws at startup.
  # nil (key absent) = the built-in default (SystemSettings::DEFAULT_RESUME_REPLAY_ENTRIES);
  # 0 is a legitimate value that disables the redraw, so it must survive as 0.
  describe '#resume_replay_entries (issue #458)' do
    it 'defaults to nil when the key is absent (the built-in default applies)' do
      expect(described_class.new({}).resume_replay_entries).to be_nil
      expect(described_class.new(resume: {}).resume_replay_entries).to be_nil
    end

    it 'reads the resume.replay_entries key' do
      expect(described_class.new(resume: { replay_entries: 12 }).resume_replay_entries).to eq(12)
    end

    it 'keeps 0 (an explicit disable), distinct from nil' do
      expect(described_class.new(resume: { replay_entries: 0 }).resume_replay_entries).to eq(0)
    end

    it 'raises on a non-integer value' do
      expect { described_class.new(resume: { replay_entries: 'many' }) }
        .to raise_error(TurnEngineError, /expected an integer/)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('replay_entries')
    end
  end

  # issue #553: whether a resumed run redraws the saved tail at all at startup.
  # Default ON (key absent = true); only an explicit false turns the automatic
  # redraw off (the record is still saved and /replay still shows it).
  describe '#resume_replay_on_startup? (issue #553)' do
    it 'defaults to true when the key is absent' do
      expect(described_class.new({}).resume_replay_on_startup?).to be(true)
      expect(described_class.new(resume: {}).resume_replay_on_startup?).to be(true)
      expect(described_class.new(resume: { replay_on_startup: nil }).resume_replay_on_startup?).to be(true)
    end

    it 'honours an explicit true' do
      expect(described_class.new(resume: { replay_on_startup: true }).resume_replay_on_startup?).to be(true)
    end

    it 'honours an explicit false (the only thing that turns the redraw off)' do
      expect(described_class.new(resume: { replay_on_startup: false }).resume_replay_on_startup?).to be(false)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('replay_on_startup')
    end
  end

  # issue #286: two OutputBuffer tail limits. tail_memory gates the consumed-front
  # trim; tasks_kept is enforced by the registry, the first consumer of the key
  # (issue #286 increment 1). Read here, enforced there.
  describe '#output tail limits (issue #286)' do
    it 'defaults to nil when the keys are absent (built-in default applies)' do
      expect(described_class.new({}).output_tail_memory).to be_nil
      # tasks_kept is NOT nil by default: a finished one-off must not pile up
      # worker threads forever (the owner's pile-up report).
      expect(described_class.new({}).output_tasks_kept).to eq(20)
    end

    # 0 is a real value, not "unset": the run keeps every finished job.
    it 'reads tasks_kept 0 as keep-all' do
      expect(described_class.new(output: { tasks_kept: 0 }).output_tasks_kept).to eq(0)
    end

    it 'reads the output.tail_memory key' do
      expect(described_class.new(output: { tail_memory: 200 }).output_tail_memory).to eq(200)
    end

    it 'reads the output.tasks_kept key' do
      expect(described_class.new(output: { tasks_kept: 5 }).output_tasks_kept).to eq(5)
    end

    it 'mentions both keys in the default template (commented out)' do
      expect(template).to include('tail_memory')
      expect(template).to include('tasks_kept')
    end
  end

  describe '#max_tool_iterations (issue #226)' do
    it 'defaults to nil when the key is absent (built-in default applies)' do
      expect(described_class.new({}).max_tool_iterations).to be_nil
    end

    it 'reads the max_tool_iterations key' do
      expect(described_class.new(max_tool_iterations: 42).max_tool_iterations).to eq(42)
    end

    it 'coerces an integer-valued string to an integer' do
      expect(described_class.new(max_tool_iterations: '42').max_tool_iterations).to eq(42)
    end

    it 'raises on a non-integer value' do
      expect { described_class.new(max_tool_iterations: 'many') }
        .to raise_error(TurnEngineError, /expected an integer/)
    end

    it 'mentions the key in the default template' do
      expect(template).to include('max_tool_iterations')
    end
  end

  # issue #435: the note cap is config-settable so a project can raise or lower
  # its memory store without a code change. nil (absent) = built-in default.
  describe '#max_memories (issue #435)' do
    it 'defaults to nil when the key is absent (built-in default applies)' do
      expect(described_class.new({}).max_memories).to be_nil
    end

    it 'reads the max_memories key' do
      expect(described_class.new(max_memories: 25).max_memories).to eq(25)
    end

    it 'coerces an integer-valued string to an integer' do
      expect(described_class.new(max_memories: '25').max_memories).to eq(25)
    end

    it 'raises on a non-integer value' do
      expect { described_class.new(max_memories: 'many') }
        .to raise_error(TurnEngineError, /expected an integer/)
    end

    it 'mentions the key in the default template' do
      expect(template).to include('max_memories')
    end
  end

  # issue #520 / #631: the sub-agent nesting cap is config-settable; nil means
  # "apply JobRegistry::DEFAULT_MAX_SPAWN_DEPTH", resolved where the registry is
  # built.
  # issue #520 / #631: the nesting cap is config-settable; nil means "apply
  # JobRegistry::DEFAULT_MAX_SPAWN_DEPTH". It now lives under 'sub_agents.max_depth'
  # (#630 grouped the sub-agent keys), with the top-level 'max_spawn_depth' still read
  # as a legacy spelling and the nested key winning when both are present.
  describe '#max_spawn_depth (issue #520, nested under sub_agents #630)' do
    it 'defaults to nil when neither spelling is present' do
      expect(described_class.new({}).max_spawn_depth).to be_nil
    end

    it 'reads the nested sub_agents.max_depth key' do
      expect(described_class.new(sub_agents: { max_depth: 2 }).max_spawn_depth).to eq(2)
    end

    it 'still reads the legacy top-level max_spawn_depth key' do
      expect(described_class.new(max_spawn_depth: 2).max_spawn_depth).to eq(2)
    end

    it 'prefers the nested key over the legacy top-level when both are present' do
      cfg = described_class.new(sub_agents: { max_depth: 4 }, max_spawn_depth: 2)
      expect(cfg.max_spawn_depth).to eq(4)
    end

    it 'mentions the legacy key in the default template' do
      expect(template).to include('max_spawn_depth')
    end
  end

  # issue #630: per-type sub-agent model profiles. A symbol-keyed hash naming a
  # profile id per launch kind; the ids are resolved later (TurnEngineFactory), so they
  # are NOT validated against the catalogue here. An unknown TYPE key is a load error
  # (a typo would silently route nothing), a blank id is dropped.
  describe '#sub_agent_models (issue #630)' do
    it 'is empty when nothing is configured' do
      expect(described_class.new({}).sub_agent_models).to eq({})
      expect(described_class.new(sub_agents: {}).sub_agent_models).to eq({})
    end

    it 'reads the models map keyed by sub-agent type' do
      cfg = described_class.new(sub_agents: { models: { explore: 'cheap', spawn: 'strong' } })
      expect(cfg.sub_agent_models).to eq(explore: 'cheap', spawn: 'strong')
    end

    it 'drops a blank id and keeps the rest' do
      cfg = described_class.new(sub_agents: { models: { explore: '  ', default: 'main' } })
      expect(cfg.sub_agent_models).to eq(default: 'main')
    end

    it 'does NOT reject an id that names no configured profile (resolved at build)' do
      cfg = described_class.new(sub_agents: { models: { explore: 'nope-not-configured' } })
      expect(cfg.sub_agent_models).to eq(explore: 'nope-not-configured')
    end

    it 'rejects an unknown sub-agent type rather than routing nothing silently' do
      expect { described_class.new(sub_agents: { models: { research: 'x' } }) }
        .to raise_error(TurnEngineError, /unknown sub-agent type 'research'/)
    end

    it 'rejects a models value that is not a mapping' do
      expect { described_class.new(sub_agents: { models: 'cheap' }) }
        .to raise_error(TurnEngineError, /must be a mapping/)
    end

    it 'mentions the nested block in the default template' do
      expect(template).to include('sub_agents')
      expect(template).to include('max_depth')
    end
  end

  # issue #622: the per-round sub-agent budget, keyed by the SAME type axis as
  # 'models'. A kind/key left unconfigured stays nil (SubAgent's built-in default
  # applies there), so this is a cap the operator may raise per kind - not a
  # thing that must be named for the run to work.
  describe '#sub_agent_limits (issue #622)' do
    it 'is empty when nothing is configured' do
      expect(described_class.new({}).sub_agent_limits).to eq({})
      expect(described_class.new(sub_agents: {}).sub_agent_limits).to eq({})
    end

    it 'reads the per-type limits map' do
      cfg = described_class.new(
        sub_agents: { limits: { explore: { max_iterations: 8, max_findings: 1500 } } })
      expect(cfg.sub_agent_limits).to eq(explore: { max_iterations: 8, max_findings: 1500 })
    end

    it 'drops a kind whose entry is empty or all-nil' do
      cfg = described_class.new(
        sub_agents: { limits: { spawn: { max_iterations: 20 }, explore: {} } })
      expect(cfg.sub_agent_limits).to eq(spawn: { max_iterations: 20 })
    end

    it 'rejects an unknown sub-agent type rather than bounding nothing silently' do
      expect { described_class.new(sub_agents: { limits: { research: { max_iterations: 1 } } }) }
        .to raise_error(TurnEngineError, /unknown sub-agent type 'research'/)
    end

    it 'rejects a limits value that is not a mapping' do
      expect { described_class.new(sub_agents: { limits: 'big' }) }
        .to raise_error(TurnEngineError, /must be a mapping/)
    end

    it 'mentions the limits block in the default template' do
      expect(template).to include('limits')
      expect(template).to include('max_iterations')
    end
  end

  # issue #714: per-type LLM parameter overrides on the SAME type axis as
  # 'models' - the lightweight alternative to declaring a second profile just to
  # move one value (typically num_ctx for a researcher). Both key levels are
  # validated at load, since a typo in a TYPE or a PARAMETER name would silently
  # change nothing; values stay as written and ParamOverrides parses them where
  # the sub-agent is built.
  describe '#sub_agent_params (issue #714)' do
    it 'is empty when nothing is configured' do
      expect(described_class.new({}).sub_agent_params).to eq({})
      expect(described_class.new(sub_agents: {}).sub_agent_params).to eq({})
    end

    it 'reads the per-type parameter map' do
      cfg = described_class.new(
        sub_agents: { params: { explore: { num_ctx: 32_768 }, spawn: { temperature: 0.2 } } })
      expect(cfg.sub_agent_params).to eq(explore: { num_ctx: 32_768 }, spawn: { temperature: 0.2 })
    end

    it 'keeps values as written (parsed later, by ParamOverrides)' do
      cfg = described_class.new(
        sub_agents: { params: { default: { reasoning_effort: 'low', num_ctx: '8192' } } })
      expect(cfg.sub_agent_params).to eq(default: { reasoning_effort: 'low', num_ctx: '8192' })
    end

    it 'drops a type whose entry is empty or all-nil' do
      cfg = described_class.new(
        sub_agents: { params: { explore: { num_ctx: 4096 }, spawn: {}, default: { temperature: nil } } })
      expect(cfg.sub_agent_params).to eq(explore: { num_ctx: 4096 })
    end

    it 'rejects an unknown sub-agent type rather than overriding nothing silently' do
      expect { described_class.new(sub_agents: { params: { research: { num_ctx: 1 } } }) }
        .to raise_error(TurnEngineError, /unknown sub-agent type 'research'/)
    end

    it 'rejects an unknown parameter name rather than ignoring the typo' do
      expect { described_class.new(sub_agents: { params: { explore: { num_context: 8192 } } }) }
        .to raise_error(TurnEngineError, /unknown parameter 'num_context'/)
    end

    it 'rejects a params value that is not a mapping' do
      expect { described_class.new(sub_agents: { params: 'big' }) }
        .to raise_error(TurnEngineError, /must be a mapping/)
    end

    it 'rejects a per-type entry that is not a mapping' do
      expect { described_class.new(sub_agents: { params: { explore: 32_768 } }) }
        .to raise_error(TurnEngineError, /'sub_agents\.params\.explore' must be a mapping/)
    end

    it 'rejects a parameter value that is not a scalar' do
      expect { described_class.new(sub_agents: { params: { explore: { num_ctx: [1, 2] } } }) }
        .to raise_error(TurnEngineError, /'sub_agents\.params\.explore\.num_ctx' must be a scalar value/)
    end

    it 'mentions the params block in the default template' do
      expect(template).to include('params:')
      expect(template).to include('num_ctx: 32768')
    end
  end

  # issue #622: the master switch for sub-agent usage. Default ON: a config that
  # predates the key keeps the behaviour it had before it existed, and only an
  # explicit false turns the whole subsystem off.
  describe '#sub_agents_enabled? (issue #622)' do
    it 'defaults to on when the key is absent' do
      expect(described_class.new({}).sub_agents_enabled?).to be(true)
      expect(described_class.new(sub_agents: {}).sub_agents_enabled?).to be(true)
      expect(described_class.new(sub_agents: { enabled: nil }).sub_agents_enabled?).to be(true)
    end

    it 'honours an explicit false (the whole agent.* family goes away)' do
      expect(described_class.new(sub_agents: { enabled: false }).sub_agents_enabled?).to be(false)
    end

    it 'honours an explicit true' do
      expect(described_class.new(sub_agents: { enabled: true }).sub_agents_enabled?).to be(true)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('enabled: true')
    end
  end

  # issue #695: the harness.restart tool gate. Off by default - relaunching
  # into updated code is a development posture, only an explicit true registers
  # the tool.
  describe '#restart_tool? (issue #695)' do
    it 'defaults to off when the key is absent' do
      expect(described_class.new({}).restart_tool?).to be(false)
    end

    it 'honours an explicit true' do
      expect(described_class.new(restart_tool: true).restart_tool?).to be(true)
    end

    it 'treats anything else as off' do
      expect(described_class.new(restart_tool: 'yes').restart_tool?).to be(false)
      expect(described_class.new(restart_tool: nil).restart_tool?).to be(false)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('# restart_tool: true')
    end
  end

  # issue #595: the spill window is config-settable for the same reason the byte
  # budget is - it bounds harness state a run writes as it goes.
  describe '#output_spill_keep (issue #595)' do
    it 'defaults to nil when the key is absent (built-in default applies)' do
      expect(described_class.new({}).output_spill_keep).to be_nil
    end

    it 'reads the output_spill_keep key' do
      expect(described_class.new(output_spill_keep: 20).output_spill_keep).to eq(20)
    end

    it 'coerces an integer-valued string to an integer' do
      expect(described_class.new(output_spill_keep: '20').output_spill_keep).to eq(20)
    end

    it 'mentions the key in the default template' do
      expect(template).to include('output_spill_keep')
    end
  end

  describe '#output_palette_name (issue #303)' do
    it 'defaults to nil when the key is absent (the default palette applies)' do
      expect(described_class.new({}).output_palette_name).to be_nil
    end

    it 'reads the output_palette key as a name' do
      expect(described_class.new(output_palette: 'basic16').output_palette_name).to eq('basic16')
    end

    it 'treats a blank value as absent' do
      expect(described_class.new(output_palette: '   ').output_palette_name).to be_nil
    end

    it 'mentions the key in the default template' do
      expect(template).to include('output_palette')
    end
  end

  describe '#editor_command (issue #298)' do
    it 'is nil when the key is absent (Ctrl+G stays Reline\'s own key)' do
      expect(described_class.new({}).editor_command).to be_nil
    end

    it 'reads the editor key as a command string' do
      expect(described_class.new(editor: 'nvim -R').editor_command).to eq('nvim -R')
    end

    it 'treats a blank value as absent' do
      expect(described_class.new(editor: '   ').editor_command).to be_nil
    end

    it 'mentions the key in the default template' do
      expect(template).to include('editor:')
      expect(template).to include('HARNESS_EDITOR')
    end
  end

  describe '#system_prompt_file (issue #223)' do
    it 'defaults to nil when the key is absent (built-in default file is used)' do
      expect(described_class.new({}).system_prompt_file).to be_nil
    end

    it 'reads the system_prompt_file key' do
      expect(described_class.new(system_prompt_file: 'prompts/my.txt')
                            .system_prompt_file).to eq('prompts/my.txt')
    end

    it 'normalises a blank value to nil' do
      expect(described_class.new(system_prompt_file: '   ').system_prompt_file).to be_nil
    end
  end
  describe '#command_safety_check (issue #224)' do
    it 'defaults to disabled when the key is absent' do
      expect(described_class.new({}).command_safety_check_enabled).to be false
    end

    it 'reads the command_safety_check key' do
      expect(described_class.new(command_safety_check: true)
                            .command_safety_check_enabled).to be true
    end

    it 'treats any non-true value as disabled' do
      expect(described_class.new(command_safety_check: 'yes').command_safety_check_enabled)
        .to be(false)
    end
  end

  describe '#command_safety_auto_approve (issue #224 follow-up)' do
    it 'defaults to disabled when the key is absent (MANUAL consent)' do
      expect(described_class.new({}).command_safety_auto_approve_enabled)
        .to be(false)
    end

    it 'reads the command_safety_auto_approve key' do
      expect(described_class.new(command_safety_auto_approve: true)
                            .command_safety_auto_approve_enabled).to be(true)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('command_safety_auto_approve')
    end
  end

  # issue #389: command_safety_auto_approve as ONE enum key for both relaxations
  # (manual | safe | denylist | safe_denylist), with a legacy true/false still
  # read as safe/manual and the separate denylist boolean ORed in. An
  # unrecognised value is a config error - a posture must never fall back
  # silently in either direction.
  describe '#command_safety_auto_approve enum (issue #389)' do
    it 'defaults to manual when the key is absent (floor stays absolute)' do
      cfg = described_class.new({})
      expect(cfg.command_safety_auto_approve_enabled).to be(false)
      expect(cfg.command_safety_denylist_safe_approve_enabled).to be(false)
    end

    it 'reads each mode into its two halves' do
      {
        'manual'        => [false, false],
        'safe'          => [true,  false],
        'denylist'      => [false, true],
        'safe_denylist' => [true,  true]
      }.each do |mode, (approve, denylist)|
        cfg = described_class.new(command_safety_auto_approve: mode)
        expect(cfg.command_safety_auto_approve_enabled).to be(approve), mode
        expect(cfg.command_safety_denylist_safe_approve_enabled).to be(denylist), mode
      end
    end

    it 'reads a legacy boolean: true = safe, false = manual' do
      legacy = described_class.new(command_safety_auto_approve: true)
      expect(legacy.command_safety_auto_approve_enabled).to be(true)
      expect(legacy.command_safety_denylist_safe_approve_enabled).to be(false)
      manual = described_class.new(command_safety_auto_approve: false)
      expect(manual.command_safety_auto_approve_enabled).to be(false)
    end

    it 'accepts the mode name case- and whitespace-insensitively' do
      cfg = described_class.new(command_safety_auto_approve: ' Safe_Denylist ')
      expect(cfg.command_safety_auto_approve_enabled).to be(true)
      expect(cfg.command_safety_denylist_safe_approve_enabled).to be(true)
    end

    it 'raises on an unrecognised mode rather than falling back silently' do
      expect { described_class.new(command_safety_auto_approve: 'yes') }
        .to raise_error(TurnEngineError, /command_safety_auto_approve must be one of/)
    end

    it 'ORs the separate denylist boolean into the enum (two-key style works)' do
      cfg = described_class.new(command_safety_auto_approve: 'safe',
                                command_safety_denylist_safe_approve: true)
      expect(cfg.command_safety_auto_approve_enabled).to be(true)
      expect(cfg.command_safety_denylist_safe_approve_enabled).to be(true)
    end

    it 'keeps the denylist half off when the separate key is not a literal true' do
      cfg = described_class.new(command_safety_denylist_safe_approve: 'yes')
      expect(cfg.command_safety_denylist_safe_approve_enabled).to be(false)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('command_safety_denylist_safe_approve')
    end
  end

  # issue #556: a profile is the harness' whole description of a model, so the
  # two things a request needs - the name the endpoint is asked for and the
  # endpoint itself - are checked when the config is read, not when the first
  # request is built. 'model:' used to be a second name for a profile; a profile
  # now has an id (what selects it) and a name (what displays it).
  describe 'model profile completeness (issue #556)' do
    it 'refuses a profile with no url' do
      expect { described_class.new(models: [{ id: 'nohost', model: 'nohost-m' }]) }
        .to raise_error(TurnEngineError, /model profile 'nohost' needs a 'url'/)
    end

    it 'refuses a profile with no id' do
      expect { described_class.new(models: [{ url: 'http://host.test/v1' }]) }
        .to raise_error(TurnEngineError, /model profile needs an 'id'/)
    end

    # A profile must name the model its endpoint answers for (#572); an id
    # selects the profile and a name only displays it - neither is a model.
    it 'refuses a profile with no model' do
      expect { described_class.new(models: [{ id: 'noModel', url: 'http://host.test/v1' }]) }
        .to raise_error(TurnEngineError, /model profile 'noModel' needs a 'model'/)
    end

    # A blank name is a blank selection key: with no id either the entry
    # identifies nothing.
    it 'refuses a blank name when it is the only identity the entry carries' do
      expect { described_class.new(models: [{ name: '  ', url: 'http://host.test/v1' }]) }
        .to raise_error(TurnEngineError, /model profile needs an 'id'/)
    end

    # 'name:' alone is the pre-'id:' config shape: it keys the profile. The model
    # is still a separate required field.
    it "reads a name-only profile's name as its id" do
      cfg = described_class.new(
        models: [{ name: 'old', url: 'http://host.test/v1', model: 'old-model' }]
      )

      expect(cfg.models.first[:id]).to eq('old')
      expect(cfg.models.first[:name]).to eq('old')
      expect(cfg.models.first[:model]).to eq('old-model')
    end

    # 'default_model:' is the historical key for the startup profile and is still read.
    it "reads the legacy default_model key as the default profile id" do
      cfg = described_class.new(
        default_model: 'qwen', models: [{ id: 'qwen', url: 'http://host.test/v1', model: 'qwen' }]
      )

      expect(cfg.default_profile_id).to eq('qwen')
      expect(cfg.resolve_profile(nil)[:id]).to eq('qwen')
    end

    # The id is what -m and a saved session resolve, so it may not be ambiguous.
    # A name: is a display label and may repeat.
    it 'refuses an id used by more than one profile' do
      expect {
        described_class.new(models: [
          { id: 'strata', name: 'fast',  url: 'http://a:11434/v1', model: 'fast-m' },
          { id: 'strata', name: 'local', url: 'http://b:11434/v1', model: 'local-m' }
        ])
      }.to raise_error(TurnEngineError, /profile id 'strata' is used by more than one entry/)
    end

    it 'refuses a url that is not http(s) rather than failing inside the transport' do
      expect {
        described_class.new(models: [{ name: 'ws', url: 'ws://host.test/v1', model: 'ws-m' }])
      }
        .to raise_error(TurnEngineError, /model profile 'ws' url must start with/)
    end

    it 'reads the model: key as the profile model (#572)' do
      profile = described_class.new(
        models: [{ id: 'legacy', url: 'http://host.test/v1', model: 'other' }]
      ).models.first

      expect(profile[:model]).to eq('other')
    end
  end

  describe 'model profile api key (issue #197)' do
    it 'reads the api key from a model profile' do
      cfg = described_class.new(models: [
        { name: 'oll', url: 'http://localhost:11434', model: 'oll-m', api: 'ollama' }
      ])
      expect(cfg.models.first[:api]).to eq('ollama')
    end

    it 'leaves api nil when the key is absent (client defaults to openai)' do
      cfg = described_class.new(models: [
        { name: 'open', url: 'http://localhost:11434/v1', model: 'open-m' }
      ])
      expect(cfg.models.first[:api]).to be_nil
    end
  end

  # 'enabled: false' keeps a profile in the config and takes it out of selection -
  # the same rule an mcp_servers entry follows.
  describe 'model profile enabled flag' do
    def profile_entry(**extra)
      { id: 'off', url: 'http://host.test/v1', model: 'off-m' }.merge(extra)
    end

    # The token is the one value whose ${VAR} expansion can kill the whole load,
    # so only the examples about that carry the reference.
    def ref_entry(**extra)
      profile_entry(token: 'Bearer ${MISSING_ENABLED_TOKEN}', **extra)
    end

    it 'defaults to enabled' do
      cfg = described_class.new(models: [profile_entry])
      expect(cfg.models.first.enabled).to be(true)
    end

    it 'reads the key as a real boolean' do
      expect(described_class.new(models: [profile_entry(enabled: true)])
        .models.first.enabled).to be(true)
      expect(described_class.new(models: [profile_entry(enabled: false)])
        .models.first.enabled).to be(false)
    end

    # to_h is the normalized-profile surface other consumers read, so the new key
    # belongs in it - and bracket access has to reach it too.
    it 'exposes the flag through to_h and bracket access' do
      profile = described_class.new(models: [profile_entry(enabled: false)]).models.first
      expect(profile.to_h[:enabled]).to be(false)
      expect(profile[:enabled]).to be(false)
    end

    # The point of the flag: a profile switched off usually has its credential
    # switched off too, so a ${VAR} that need not resolve must not kill the run.
    it 'does not require a disabled profile token to resolve' do
      ENV.delete('MISSING_ENABLED_TOKEN')
      expect { described_class.new(models: [ref_entry(enabled: false)]) }
        .not_to raise_error
    end

    it 'keeps a disabled profile token literal' do
      cfg = described_class.new(models: [ref_entry(enabled: false)])
      expect(cfg.models.first[:token]).to eq('Bearer ${MISSING_ENABLED_TOKEN}')
    end

    it 'still requires an enabled profile token to resolve' do
      ENV.delete('MISSING_ENABLED_TOKEN')
      expect { described_class.new(models: [ref_entry]) }
        .to raise_error(TurnEngineError, /references \$\{MISSING_ENABLED_TOKEN\}/)
    end

    # A quoted "false" is refused rather than coerced: !!-style coercion reads the
    # STRING as true, so the one direction a mistake matters - the user believes
    # the profile is off and a run selects it anyway - would be silent.
    it 'refuses an enabled that is not true or false' do
      expect { described_class.new(models: [profile_entry(enabled: 'false')]) }
        .to raise_error(TurnEngineError, /model profile 'off' has an 'enabled' that is not/)
      expect { described_class.new(models: [profile_entry(enabled: nil)]) }
        .to raise_error(TurnEngineError, /has an 'enabled' that is not true or false/)
    end

    it 'refuses to select a disabled profile' do
      cfg = described_class.new(models: [profile_entry(enabled: false)])
      expect { cfg.resolve_profile('off') }
        .to raise_error(TurnEngineError, "model profile 'off' is disabled in the config")
    end

    it 'still selects an enabled one' do
      cfg = described_class.new(models: [profile_entry(enabled: true)])
      expect(cfg.resolve_profile('off')[:id]).to eq('off')
    end

    # A default that is switched off cannot be what a new run uses; saying so at
    # load beats "unknown profile" for an id that IS configured.
    it 'refuses a disabled default_profile_id' do
      expect { described_class.new(default_profile_id: 'off',
                                   models: [profile_entry(enabled: false)]) }
        .to raise_error(TurnEngineError,
          /'default_profile_id' names a disabled model profile 'off'/)
    end
  end

  # issue #221: the two consent-posture keys. YOLO is opt-in (default OFF -
  # the harness never assumes the user wants consent removed); bang
  # confirmation defaults to ON (today's behavior) and is turned off
  # explicitly.
  describe '#yolo_enabled? / #bang_requires_confirmation? (issue #221)' do
    it 'defaults yolo to off and bang confirmation to on' do
      cfg = described_class.new({})
      expect(cfg.yolo_enabled?).to be(false)
      expect(cfg.bang_requires_confirmation?).to be(true)
    end

    it 'reads the yolo key' do
      expect(described_class.new(yolo: true).yolo_enabled?).to be(true)
      # A truthy junk value must not enable YOLO (same coercion as everywhere
      # else in consent state).
      expect(described_class.new(yolo: 'yes').yolo_enabled?).to be(false)
      expect(described_class.new(yolo: nil).yolo_enabled?).to be(false)
    end

    it 'reads the bang_requires_confirmation key' do
      expect(described_class.new(bang_requires_confirmation: false)
                            .bang_requires_confirmation?).to be(false)
      expect(described_class.new(bang_requires_confirmation: true)
                            .bang_requires_confirmation?).to be(true)
      # nil = key absent = the ON default (only an explicit false disables).
      expect(described_class.new(bang_requires_confirmation: nil)
                            .bang_requires_confirmation?).to be(true)
      expect(described_class.new(bang_requires_confirmation: 'no')
                            .bang_requires_confirmation?).to be(false)
    end

    it 'mentions both keys in the default template (commented out)' do
      expect(template).to include('yolo:')
      expect(template).to include('bang_requires_confirmation')
    end
  end

  # issue #28: the streaming posture. Opt-in (default OFF): a server or proxy
  # that mishandles a streamed response must keep working with no config at
  # all. A profile's own key is tri-state so it can OVERRIDE the global one in
  # either direction.
  describe '#streaming_enabled? / profile streaming key (issue #28)' do
    it 'defaults to off' do
      expect(described_class.new({}).streaming_enabled?).to be(false)
    end

    it 'reads the global streaming key' do
      expect(described_class.new(streaming: true).streaming_enabled?).to be(true)
      # Truthy junk does not enable it (same coercion as every other posture).
      expect(described_class.new(streaming: 'yes').streaming_enabled?).to be(false)
      expect(described_class.new(streaming: nil).streaming_enabled?).to be(false)
    end

    it 'reads a profile streaming key' do
      cfg = described_class.new(models: [{ name: 'a', url: 'http://host.test/v1', model: 'a-m', streaming: true }])

      expect(cfg.models.first[:streaming]).to be(true)
    end

    # nil means "this profile says nothing", so the global key decides; false
    # means "this profile opts out", so it overrides a global true.
    it 'leaves the profile key nil when absent, and false when set false' do
      cfg = described_class.new(models: [
        { name: 'silent', url: 'http://host.test/v1', model: 'silent-m' },
        { name: 'off', url: 'http://host.test/v1', model: 'off-m', streaming: false },
        { name: 'on', url: 'http://host.test/v1', model: 'on-m', streaming: true }
      ])

      expect(cfg.models.map { |m| m[:streaming] }).to eq([nil, false, true])
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('streaming')
    end
  end

  # issue #449: vision is a property of ONE model, declared in its profile.
  # The harness never guesses that an unconfigured model can see images, so a
  # profile that does not say so is text-only.
  describe 'profile vision key (issue #449)' do
    it 'defaults a profile to not-declared (false, not nil)' do
      cfg = described_class.new(models: [{ name: 'plain', url: 'http://host.test/v1', model: 'plain-m' }])

      expect(cfg.models.first[:vision]).to be(false)
    end

    it 'reads an explicit true' do
      cfg = described_class.new(models: [{ name: 'v', url: 'http://host.test/v1', model: 'v-m', vision: true }])

      expect(cfg.models.first[:vision]).to be(true)
    end

    it 'treats truthy junk as not declared (the same coercion as every posture)' do
      cfg = described_class.new(models: [{ name: 'a', url: 'http://host.test/v1', model: 'a-m', vision: 'yes' }])

      expect(cfg.models.first[:vision]).to be(false)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('vision')
    end
  end

  # issue #449: the inline budget a vision model may be given. Half of it is
  # per-profile so a small-window vision model can be given a smaller budget
  # than a large one.
  describe '#mcp_image_limits (issue #449)' do
    it 'fills every limit with the built-in default when the key is absent' do
      expect(described_class.new({}).mcp_image_limits)
        .to eq(described_class::MCP_IMAGE_LIMIT_DEFAULTS)
    end

    it 'reads the global block, filling only the keys it leaves out' do
      cfg = described_class.new(mcp_images: { inline_max_images: 2 })

      expect(cfg.mcp_image_limits).to eq(
        inline_max_bytes:  1_500_000,
        inline_max_images: 2,
        inline_max_tokens: 40_000
      )
    end

    it 'reads the blob store dir, defaulting to the turn_engine content dir' do
      expect(described_class.new({}).mcp_images_dir).to eq('.harness/content')
      expect(described_class.new(mcp_images: { dir: 'build/images' }).mcp_images_dir)
        .to eq('build/images')
      expect(described_class.new(mcp_images: { dir: '   ' }).mcp_images_dir)
        .to eq('.harness/content')
    end

    it 'mentions the block in the default template (commented out)' do
      expect(template).to include('mcp_images')
      expect(template).to include('inline_max_tokens')
    end

    # A limit is a budget: 0 is not "no images", it is a half-typed block, and a
    # silent fallback to "inline nothing" would read as a broken MCP image path.
    it 'refuses a zero or negative limit' do
      expect { described_class.new(mcp_images: { inline_max_bytes: 0 }) }
        .to raise_error(TurnEngineError, /positive integer/)
      expect { described_class.new(mcp_images: { inline_max_images: -3 }) }
        .to raise_error(TurnEngineError, /positive integer/)
    end

    it 'refuses a non-numeric limit' do
      expect { described_class.new(mcp_images: { inline_max_images: 'many' }) }
        .to raise_error(TurnEngineError, /integer/)
    end

    # Tri-state like 'streaming': a profile that says nothing must NOT shadow the
    # global block with the built-in defaults.
    it 'leaves the profile block nil when absent, and normalizes it when given' do
      cfg = described_class.new(
        mcp_images: { inline_max_images: 9 },
        models: [
          { name: 'inherited', url: 'http://host.test/v1', model: 'inherited-m' },
          { name: 'small', url: 'http://host.test/v1', model: 'small-m', mcp_images: { inline_max_tokens: 2000 } }
        ])

      expect(cfg.models.first[:mcp_images]).to be_nil
      expect(cfg.models.last[:mcp_images]).to eq(
        inline_max_bytes: 1_500_000, inline_max_images: 4, inline_max_tokens: 2000)
      expect(cfg.mcp_image_limits[:inline_max_images]).to eq(9)
    end
  end

  # issue #106: markdown rendering of the assistant answer. Opt-in (default OFF):
  # a run with no config keeps the plain verbatim :response.
  describe '#markdown_enabled? (issue #106)' do
    it 'defaults to off' do
      expect(described_class.new({}).markdown_enabled?).to be(false)
    end

    it 'reads the global markdown key' do
      expect(described_class.new(markdown: true).markdown_enabled?).to be(true)
      expect(described_class.new(markdown: 'yes').markdown_enabled?).to be(false)
      expect(described_class.new(markdown: nil).markdown_enabled?).to be(false)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('markdown')
    end
  end

  # issue #106: the table-width basis for markdown rendering. nil = the renderer's
  # default (80% of the terminal); an explicit integer is used as-is.
  describe '#markdown_max_width (issue #106)' do
    it 'is nil when the config says nothing (the renderer picks 80% of the terminal)' do
      expect(described_class.new({}).markdown_max_width).to be_nil
    end

    it 'reads an explicit integer column count' do
      expect(described_class.new(markdown_max_width: 120).markdown_max_width).to eq(120)
    end

    it 'accepts a numeric string (int_or_nil coercion)' do
      expect(described_class.new(markdown_max_width: '100').markdown_max_width).to eq(100)
    end

    it 'raises on a non-numeric value (a width is a count, not prose)' do
      expect { described_class.new(markdown_max_width: 'wide') }
        .to raise_error(TurnEngineError, /expected an integer/)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('markdown_max_width')
    end
  end

  # issue #784: the reasoning display cap - a COUNT: nil = no cap (the default),
  # 0 = none drawn, an Integer = the ceiling on one entry's wrapped lines.
  describe '#reasoning_lines (issue #784)' do
    it 'is nil when the config says nothing (reasoning drawn in full)' do
      expect(described_class.new({}).reasoning_lines).to be_nil
    end

    it 'reads an explicit integer ceiling' do
      expect(described_class.new(reasoning_lines: 20).reasoning_lines).to eq(20)
    end

    it 'reads 0 as off (a count, not a switch - only nil means the default)' do
      expect(described_class.new(reasoning_lines: 0).reasoning_lines).to eq(0)
    end

    it 'accepts a numeric string (int_or_nil coercion)' do
      expect(described_class.new(reasoning_lines: '16').reasoning_lines).to eq(16)
    end

    it 'raises on a non-numeric value (a cap is a count, not prose)' do
      expect { described_class.new(reasoning_lines: 'all') }
        .to raise_error(TurnEngineError, /expected an integer/)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('reasoning_lines')
    end
  end

  # issue #48: external MCP servers. Opt-in: an empty list means the MCP code
  # path never runs. Each entry names one server reached either as a spawned
  # command ({ name:, command:, args:, env: }) or as a remote url
  # ({ name:, url:, headers: }) - issue #402.
  describe '#mcp_servers (issue #48)' do
    it 'is empty when the key is absent (no MCP code path runs)' do
      expect(described_class.new({}).mcp_servers).to eq([])
    end

    it 'is empty for an explicit empty list' do
      expect(described_class.new(mcp_servers: []).mcp_servers).to eq([])
    end

    it 'normalizes a full entry (name, command, args, env)' do
      cfg = described_class.new(mcp_servers: [
        { name: 'fs', command: 'npx', args: ['-y', 'srv'], env: { 'KEY' => 'v' } }
      ])
      expect(cfg.mcp_servers).to eq(
        [{ name: 'fs', enabled: true, command: 'npx', args: ['-y', 'srv'],
           env: { 'KEY' => 'v' } }]
      )
    end

    it 'defaults args to [] and env to {} when they are omitted' do
      cfg = described_class.new(mcp_servers: [{ name: 'fs', command: 'ruby' }])
      expect(cfg.mcp_servers).to eq(
        [{ name: 'fs', enabled: true, command: 'ruby', args: [], env: {} }]
      )
    end

    it 'stringifies args and env keys (YAML may carry symbols/ints)' do
      cfg = described_class.new(mcp_servers: [
        { name: 'fs', command: 'ruby', args: [1, :x], env: { count: 2 } }
      ])
      entry = cfg.mcp_servers.first
      expect(entry[:args]).to eq(%w[1 x])
      expect(entry[:env]).to eq('count' => '2')
    end

    it 'raises when an entry is not a mapping' do
      expect { described_class.new(mcp_servers: ['npx']) }
        .to raise_error(TurnEngineError, /must be a mapping/)
    end

    it 'raises when an entry has neither a command nor a url' do
      expect { described_class.new(mcp_servers: [{ command: 'npx' }]) }
        .to raise_error(TurnEngineError, /needs a 'name'/)
      expect { described_class.new(mcp_servers: [{ name: 'fs', id: 'fs' }]) }
        .to raise_error(TurnEngineError, /needs a 'name' and one of 'command' or 'url'/)
    end

    it 'normalizes an http entry (name, url, headers)' do
      cfg = described_class.new(mcp_servers: [
        { name: 'remote', url: 'https://example.com/mcp',
          headers: { 'Authorization' => 'Bearer t' } }
      ])
      expect(cfg.mcp_servers).to eq(
        [{ name: 'remote', enabled: true, url: 'https://example.com/mcp',
           headers: { 'Authorization' => 'Bearer t' } }]
      )
    end

    it 'defaults headers to {} on a url entry and carries no command keys' do
      cfg = described_class.new(mcp_servers: [{ name: 'remote', url: 'http://localhost:8080/mcp' }])

      expect(cfg.mcp_servers).to eq(
        [{ name: 'remote', enabled: true, url: 'http://localhost:8080/mcp', headers: {} }]
      )
    end

    it 'stringifies headers keys and values (they reach HTTP headers)' do
      cfg = described_class.new(mcp_servers: [
        { name: 'remote', url: 'https://example.com/mcp', headers: { count: 2 } }
      ])

      expect(cfg.mcp_servers.first[:headers]).to eq('count' => '2')
    end

    it 'rejects a url entry that is not http(s) rather than failing inside connect' do
      expect { described_class.new(mcp_servers: [{ name: 'r', url: 'ws://example.com/mcp' }]) }
        .to raise_error(TurnEngineError, /url must start with http:\/\/ or https:\/\//)
    end

    it 'rejects an entry with both transports (the turn_engine would have to guess)' do
      expect {
        described_class.new(mcp_servers: [
          { name: 'both', command: 'npx', url: 'https://example.com/mcp' }
        ])
      }.to raise_error(TurnEngineError, /'both' has both 'command' and 'url'/)
    end

    it 'accepts both kinds in one list' do
      cfg = described_class.new(mcp_servers: [
        { name: 'fs', command: 'npx' },
        { name: 'remote', url: 'https://example.com/mcp' }
      ])

      expect(cfg.mcp_servers.map { |e| e.keys }).to eq(
        [[:name, :enabled, :command, :args, :env], [:name, :enabled, :url, :headers]]
      )
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('mcp_servers')
      expect(template).to include('Opt-in')
      expect(template).to include('url:')
      expect(template).to include('headers:')
    end
  end

  # issue #385: dirs the YOLO posture never auto-covers. nil (key absent) means
  # FileList applies its default (local/); an explicit list replaces it.
  describe '#protected_dirs (issue #385)' do
    it 'is nil when the key is absent (FileList applies its default, local/)' do
      expect(described_class.new({}).protected_dirs).to be_nil
    end

    it 'reads an explicit list' do
      cfg = described_class.new(protected_dirs: %w[secrets private])
      expect(cfg.protected_dirs).to eq(%w[secrets private])
    end

    it 'an explicit empty list is honored (protects nothing), distinct from nil' do
      expect(described_class.new(protected_dirs: []).protected_dirs).to eq([])
    end

    it 'trims a trailing slash so a config local/ still matches the prefix shape' do
      cfg = described_class.new(protected_dirs: ['local/', 'private/'])
      expect(cfg.protected_dirs).to eq(%w[local private])
    end

    it 'drops blank entries' do
      cfg = described_class.new(protected_dirs: ['secrets', '', '  '])
      expect(cfg.protected_dirs).to eq(['secrets'])
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('protected_dirs')
    end
  end

  # issue #384: the standing file-access grant on the working directory. The
  # KEY default is on (a run stops asking per file); the getter keeps the same
  # tri-state shape as auto_save - only an explicit false disables it.
  describe '#grant_workdir? (issue #384)' do
    it 'defaults to on when the key is absent' do
      expect(described_class.new({}).grant_workdir?).to be(true)
      expect(described_class.new(grant_workdir: nil).grant_workdir?).to be(true)
    end

    it 'honours an explicit true' do
      expect(described_class.new(grant_workdir: true).grant_workdir?).to be(true)
    end

    it 'honours an explicit false (the opt-out back to per-file consent)' do
      expect(described_class.new(grant_workdir: false).grant_workdir?).to be(false)
    end

    # Truthy junk does not enable it, and a value that is not exactly true does
    # not stay on (the auto_save / bang_requires_confirmation coercion).
    it 'treats a non-boolean value as disabled' do
      expect(described_class.new(grant_workdir: 'yes').grant_workdir?).to be(false)
      expect(described_class.new(grant_workdir: 'no').grant_workdir?).to be(false)
    end

    it 'mentions the key in the default template' do
      expect(template).to include('grant_workdir')
    end
  end

  # issue #33: web.fetch may not connect to a private / loopback / link-local
  # address unless the USER asked for it. It is a user-side posture like yolo:
  # no tool argument reaches it.
  describe '#web_fetch_allow_private? (issue #33)' do
    it 'defaults to off' do
      expect(described_class.new({}).web_fetch_allow_private?).to be(false)
    end

    it 'reads the key' do
      expect(described_class.new(web_fetch_allow_private: true).web_fetch_allow_private?).to be(true)
      expect(described_class.new(web_fetch_allow_private: false).web_fetch_allow_private?).to be(false)
      # Truthy junk does not enable it (same coercion as every other posture).
      expect(described_class.new(web_fetch_allow_private: 'yes').web_fetch_allow_private?).to be(false)
      expect(described_class.new(web_fetch_allow_private: nil).web_fetch_allow_private?).to be(false)
    end

    it 'mentions the key in the default template (commented out)' do
      expect(template).to include('web_fetch_allow_private')
      # The template must say what it does NOT lift, or it reads as a general
      # "allow local network" switch.
      expect(template).to include('link-local')
      expect(template).to include('Opt-in')
    end
  end

  # issue #422: a ${NAME} in a model token or an mcp_servers env/header VALUE
  # is replaced by the ENV of that name, so the secret never lives in the file.
  describe '#expand_env in config values (issue #422)' do
    def with_env(name, value)
      ENV[name] = value
      yield
    ensure
      ENV.delete(name)
    end

    def profile_token(token)
      described_class.new(models: [{ name: 'm', url: 'http://host.test/v1', model: 'm-m', token: token }]).models.first[:token]
    end

    it 'a plain token is untouched' do
      expect(profile_token('sk-abc')).to eq('sk-abc')
    end

    # A bare $ (not ${NAME}) is literal: real keys often contain $, and this
    # must not be mistaken for a reference.
    it 'a value containing a bare $ is literal' do
      expect(profile_token('sk-pl$ain$with$dollars')).to eq('sk-pl$ain$with$dollars')
    end

    # ${NAME} where NAME is not a legal identifier stays literal too (the regex
    # is strict on purpose).
    it 'a ${...} with a non-identifier name is literal' do
      expect(profile_token('foo${bad-name}')).to eq('foo${bad-name}')
    end

    it 'expands a whole-var token from the environment' do
      with_env('OPENAI_TOKEN_422', 'sk-live-123') do
        expect(profile_token('${OPENAI_TOKEN_422}')).to eq('sk-live-123')
      end
    end

    it 'expands a var embedded in a template' do
      with_env('API_KEY_422', 'k1') do
        expect(profile_token('Bearer ${API_KEY_422}')).to eq('Bearer k1')
      end
    end

    it 'expands several references in one value' do
      with_env('A_422', 'a') do
        with_env('B_422', 'b') do
          expect(profile_token('${A_422}-${B_422}')).to eq('a-b')
        end
      end
    end

    # A missing reference is a config error naming the var, not a silent empty.
    it 'a missing reference raises, naming the var' do
      ENV.delete('MISSING_422')
      expect { profile_token('${MISSING_422}') }
        .to raise_error(TurnEngineError, /references \$\{MISSING_422\} but MISSING_422 is not set/)
    end

    it 'a var set to an empty string expands to empty' do
      with_env('EMPTY_422', '') do
        expect(profile_token('x${EMPTY_422}y')).to eq('xy')
      end
    end

    it 'expands an mcp_servers command env value' do
      with_env('MCP_KEY_422', 'secret') do
        cfg = described_class.new(mcp_servers: [
          { name: 'fs', command: 'ruby', env: { 'KEY' => '${MCP_KEY_422}' } }
        ])
        expect(cfg.mcp_servers.first[:env]).to eq('KEY' => 'secret')
      end
    end

    # An HTTP header value embeds the secret; the header NAME stays literal,
    # only the value is expanded.
    it 'expands an mcp_servers http header value, keeping the header name' do
      with_env('API_KEY_422', 'k1') do
        cfg = described_class.new(mcp_servers: [
          { name: 'remote', url: 'https://x/mcp',
            headers: { 'Authorization' => 'Bearer ${API_KEY_422}' } }
        ])
        expect(cfg.mcp_servers.first[:headers]).to eq('Authorization' => 'Bearer k1')
      end
    end

    # The config file holds only the reference, so a screenshot of it cannot
    # show the secret - the whole point of the feature.
    it 'a token that references ENV is never a literal secret in the parsed value' do
      with_env('SECRET_422', 'super-secret-value') do
        token = profile_token('${SECRET_422}')
        # The expanded in-memory value IS the secret, but the config never
        # stored it: only the var name appears in the input hash.
        expect(token).to eq('super-secret-value')
        expect(described_class::ENV_REF).to match('${SECRET_422}')
      end
    end
  end
end
