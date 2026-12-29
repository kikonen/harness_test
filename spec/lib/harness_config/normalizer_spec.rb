# frozen_string_literal: true

require 'spec_helper'
require 'harness_config'

RSpec.describe HarnessConfig::Normalizer do
  def profile(id)
    { id:, model: "#{id}-model", url: 'http://host.test/v1' }
  end

  describe '.tasks_kept_or_default' do
    it 'falls back to the built-in default when the key is absent' do
      expect(described_class.tasks_kept_or_default(nil))
        .to eq(HarnessConfig::TASKS_KEPT_DEFAULT)
    end

    it 'reads 0 as a real value: keep every finished job' do
      expect(described_class.tasks_kept_or_default(0)).to eq(0)
    end
  end

  describe '.normalize_models' do
    it 'builds one validated profile per entry' do
      profiles = described_class.normalize_models([profile('a'), profile('b')])
      expect(profiles.map(&:id)).to eq(%w[a b])
    end

    it 'raises on a duplicate id - a selection would be ambiguous' do
      expect { described_class.normalize_models([profile('a'), profile('a')]) }
        .to raise_error(TurnEngineError, /used by more than one entry/)
    end

    it 'raises when an entry is not a valid profile' do
      expect { described_class.normalize_models([{ id: 'x' }]) }
        .to raise_error(TurnEngineError, /needs a 'model'/)
    end

    it 'fills a profile-declared mcp_images block with the defaults' do
      defaults = HarnessConfig::MCP_IMAGE_LIMIT_DEFAULTS
      entry = profile('img').merge(mcp_images: { inline_max_tokens: 2000 })
      limits = described_class.normalize_models([entry]).first[:mcp_images]
      expect(limits).to eq(defaults.merge(inline_max_tokens: 2000))
    end
  end

  describe '.normalize_mcp_servers' do
    it 'normalizes a command entry' do
      entry = { name: ' fs ', command: 'mcp-fs', args: [:sym] }
      expect(described_class.normalize_mcp_servers([entry])).to eq(
        [{ name: 'fs', enabled: true, command: 'mcp-fs', args: ['sym'], env: {} }]
      )
    end

    it 'normalizes a url entry' do
      entry = { name: 'r', url: 'https://x.test/mcp' }
      result = described_class.normalize_mcp_servers([entry]).first
      expect(result).to eq(
        name: 'r', enabled: true, url: 'https://x.test/mcp', headers: {}
      )
    end

    # The flag exists to keep an entry (and its args/env/headers) while the server
    # stays off, so both transports have to carry it.
    it 'defaults enabled to true and honours an explicit false on either transport' do
      command = described_class.normalize_mcp_servers(
        [{ name: 'c', command: 'x', enabled: false }]
      ).first
      url = described_class.normalize_mcp_servers(
        [{ name: 'u', url: 'https://x.test/mcp', enabled: false }]
      ).first

      expect(command[:enabled]).to be false
      expect(url[:enabled]).to be false
      # The entry survives WITH its transport, which is the point of the flag.
      expect(command[:command]).to eq('x')
      expect(url[:url]).to eq('https://x.test/mcp')
    end

    # !!-coercion would read the STRING "false" as true: the user believes the
    # server is off and it runs anyway, silently.
    it 'refuses an enabled that is not true or false' do
      entry = { name: 'n', command: 'c', enabled: 'false' }
      expect { described_class.normalize_mcp_servers([entry]) }
        .to raise_error(TurnEngineError, /not true or false/)
    end

    it 'refuses an entry with no name' do
      expect { described_class.normalize_mcp_servers([{ command: 'x' }]) }
        .to raise_error(TurnEngineError, /needs a 'name'/)
    end

    it 'refuses an entry with neither transport' do
      expect { described_class.normalize_mcp_servers([{ name: 'n' }]) }
        .to raise_error(TurnEngineError, /one of 'command' or 'url'/)
    end

    it 'refuses an entry with both transports' do
      entry = { name: 'n', command: 'c', url: 'https://x.test/mcp' }
      expect { described_class.normalize_mcp_servers([entry]) }
        .to raise_error(TurnEngineError, /both 'command' and 'url'/)
    end

    it 'refuses a non-mapping entry' do
      expect { described_class.normalize_mcp_servers(['nope']) }
        .to raise_error(TurnEngineError, /must be a mapping/)
    end

    it 'stringifies env keys and values' do
      entry = { name: 'n', command: 'c', env: { TOKEN: 42 } }
      env = described_class.normalize_mcp_servers([entry]).first[:env]
      expect(env).to eq('TOKEN' => '42')
    end

    it 'raises when an env value references an unset variable' do
      entry = { name: 'n', command: 'c', env: { T: '${HARNESS_SPEC_NOT_SET_VAR}' } }
      expect { described_class.normalize_mcp_servers([entry]) }
        .to raise_error(TurnEngineError, /HARNESS_SPEC_NOT_SET_VAR/)
    end
    # The point of 'enabled: false': the server is off, and "off for now" usually
    # means its credential is not configured either. Requiring the variable made a
    # DISABLED entry kill the whole run at startup.
    it 'does not require an unset variable on a disabled entry' do
      entry = { name: 'n', url: 'https://x.test/mcp', enabled: false,
                headers: { 'A' => 'Bearer ${HARNESS_SPEC_NOT_SET_VAR}' } }

      expect { described_class.normalize_mcp_servers([entry]) }.not_to raise_error
    end

    it 'keeps the reference literal on a disabled entry instead of resolving it' do
      entry = { name: 'n', url: 'https://x.test/mcp', enabled: false,
                headers: { 'A' => 'Bearer ${HARNESS_SPEC_NOT_SET_VAR}' } }

      # The value is never sent while disabled, so the raw template is harmless -
      # and it re-expands on the config load that turns the entry back on.
      headers = described_class.normalize_mcp_servers([entry]).first[:headers]
      expect(headers).to eq('A' => 'Bearer ${HARNESS_SPEC_NOT_SET_VAR}')
    end

    # The enabled path keeps #422's behaviour: a typo'd or missing variable is a
    # config error, not a silently empty Authorization header.
    it 'still raises for an ENABLED entry that references an unset variable' do
      entry = { name: 'n', url: 'https://x.test/mcp',
                headers: { 'A' => 'Bearer ${HARNESS_SPEC_NOT_SET_VAR}' } }

      expect { described_class.normalize_mcp_servers([entry]) }
        .to raise_error(TurnEngineError, /HARNESS_SPEC_NOT_SET_VAR/)
    end

    # Disabling switches the server off; it does not excuse a broken entry.
    it 'still validates a disabled entry\'s transport' do
      entry = { name: 'n', enabled: false, url: 'ws://x.test/mcp' }
      expect { described_class.normalize_mcp_servers([entry]) }
        .to raise_error(TurnEngineError, /must start with http/)
    end

  end

  describe '.normalize_mcp_images' do
    it 'fills every absent key with the built-in default' do
      expect(described_class.normalize_mcp_images(nil))
        .to eq(HarnessConfig::MCP_IMAGE_LIMIT_DEFAULTS)
    end

    it 'keeps the typed keys and fills the rest' do
      defaults = HarnessConfig::MCP_IMAGE_LIMIT_DEFAULTS
      result = described_class.normalize_mcp_images(inline_max_images: 2)
      expect(result[:inline_max_images]).to eq(2)
      expect(result[:inline_max_bytes]).to eq(defaults[:inline_max_bytes])
    end

    it 'refuses a zero limit - a budget of 0 is a typo' do
      expect { described_class.normalize_mcp_images(inline_max_images: 0) }
        .to raise_error(TurnEngineError, /positive integer/)
    end
  end

  describe '.normalize_protected_dirs' do
    it 'drops blanks and trims a trailing slash' do
      list = [' local/ ', '', 'data']
      expect(described_class.normalize_protected_dirs(list)).to eq(%w[local data])
    end
  end

  describe '.normalize_sub_agent_models' do
    it 'returns an empty map when nothing is configured' do
      expect(described_class.normalize_sub_agent_models(nil)).to eq({})
    end

    it 'keys the configured types and drops blank ids' do
      result = described_class.normalize_sub_agent_models(
        { explore: 'cheap', spawn: '  ', default: 'main' }
      )
      expect(result).to eq(explore: 'cheap', default: 'main')
    end

    it 'refuses an unknown type rather than routing nothing silently' do
      expect { described_class.normalize_sub_agent_models(research: 'x') }
        .to raise_error(TurnEngineError, /unknown sub-agent type 'research'/)
    end

    it 'refuses a value that is not a mapping' do
      expect { described_class.normalize_sub_agent_models('cheap') }
        .to raise_error(TurnEngineError, /must be a mapping/)
    end
  end

  describe '.normalize_sub_agent_limits' do
    it 'returns an empty map when nothing is configured' do
      expect(described_class.normalize_sub_agent_limits(nil)).to eq({})
    end

    it 'normalizes the round budget and drops an empty one' do
      result = described_class.normalize_sub_agent_limits(
        { explore: { max_iterations: 5 }, spawn: {} }
      )
      expect(result).to eq(explore: { max_iterations: 5 })
    end

    it 'refuses an entry that is not a mapping' do
      expect { described_class.normalize_sub_agent_limits(explore: 5) }
        .to raise_error(TurnEngineError, /must be a mapping/)
    end

    it 'refuses an unknown type' do
      entry = { research: { max_iterations: 1 } }
      expect { described_class.normalize_sub_agent_limits(entry) }
        .to raise_error(TurnEngineError, /unknown sub-agent type 'research'/)
    end
  end

  describe '.normalize_sub_agent_params' do
    it 'returns an empty map when nothing is configured' do
      expect(described_class.normalize_sub_agent_params(nil)).to eq({})
    end

    it 'keeps the typed parameter overrides' do
      result = described_class.normalize_sub_agent_params(explore: { num_ctx: 32_768 })
      expect(result).to eq(explore: { num_ctx: 32_768 })
    end

    it 'refuses an unknown parameter name' do
      expect { described_class.normalize_sub_agent_params(explore: { nope: 1 }) }
        .to raise_error(TurnEngineError, /unknown parameter 'nope'/)
    end

    it 'refuses a non-scalar value' do
      expect { described_class.normalize_sub_agent_params(explore: { num_ctx: [1] }) }
        .to raise_error(TurnEngineError, /must be a scalar value/)
    end

    it 'refuses a value that is not a mapping' do
      expect { described_class.normalize_sub_agent_params('cheap') }
        .to raise_error(TurnEngineError, /must be a mapping/)
    end
  end

  describe '.command_safety_mode' do
    let(:modes) { HarnessConfig::SAFETY_MODES }

    it 'maps nil and false to manual, true to safe' do
      expect(described_class.command_safety_mode(nil)).to eq(modes['manual'])
      expect(described_class.command_safety_mode(false)).to eq(modes['manual'])
      expect(described_class.command_safety_mode(true)).to eq(modes['safe'])
    end

    it 'reads the enum, ignoring case and padding' do
      expect(described_class.command_safety_mode(' SAFE_Denylist '))
        .to eq(modes['safe_denylist'])
    end

    it 'refuses an unknown mode rather than silently relaxing' do
      expect { described_class.command_safety_mode('yolo') }
        .to raise_error(TurnEngineError, /must be one of/)
    end
  end
end
