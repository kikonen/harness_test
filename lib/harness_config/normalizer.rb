# frozen_string_literal: true

require_relative "../config_scalar"
require_relative "../turn_engine_error"
require_relative "../model_profile"
require_relative "../param_overrides"

# -- HarnessConfig::Normalizer --------------------------------------------
#
# The normalizations HarnessConfig#initialize performs on the raw config
# hash: defaults filled, blanks dropped, bad values raised as a TurnEngineError
# naming the key. The constants they read stay on HarnessConfig (several are
# public API); this file reopens the class and nests the module inside it,
# so they resolve by lexical nesting.
class HarnessConfig
  module Normalizer
    module_function

    # The output.tasks_kept read: nil (key absent) means the built-in default;
    # 0 is a real value: keep every finished job.
    def tasks_kept_or_default(val)
      val.nil? ? TASKS_KEPT_DEFAULT : ConfigScalar.int_or_nil(val)
    end

    # Each entry becomes a ModelProfile (which validates its own fields); the only cross-entry
    # rule is that ids are unique - a duplicate makes a selection and a resumed run silently ambiguous.
    def normalize_models(list)
      profiles = list.map { |entry| ModelProfile.new(entry) }
      # Each profile answers its own validity; a config error names the profile.
      profiles.each(&:valid!)
      # A profile that declares an mcp_images: block owns a full budget (the same defaults fill
      # a half-typed block as the global key uses).
      profiles.each { |p| p.normalize_image_limits(MCP_IMAGE_LIMIT_DEFAULTS) }

      duplicate = profiles.map(&:id).tally.find { |_, count| count > 1 }&.first
      raise TurnEngineError,
        "model profile id '#{duplicate}' is used by more than one entry " \
          "(an id selects exactly one profile)" if duplicate

      profiles
    end

    # Normalize each mcp_servers entry. A server needs a name (the tool namespace) and exactly
    # ONE way to reach it: a command to spawn (stdio) or a url to connect to (HTTP/SSE). args/env
    # belong to a command entry, headers to a url entry; both optional. Every mismatch is a config
    # error rather than a silently degraded server: a server that quietly did not load reads as
    # "my MCP tools are there" when they are not. An entry with BOTH transports is refused too -
    # they reach different trust boundaries (a local program vs. a remote host).
    #
    # 'enabled' (default true) keeps an entry in the config without reaching it: the point is to
    # keep its args/env/headers and turn the server off, which deleting the entry would lose.
    def normalize_mcp_servers(list)
      list.map do |entry|
        raise TurnEngineError,
          "each entry in 'mcp_servers' must be a mapping" unless entry.is_a?(Hash)

        name    = require_name(entry)
        enabled = require_enabled(entry, name)
        command = ConfigScalar.nonblank(entry[:command])
        url     = ConfigScalar.nonblank(entry[:url])

        if command.nil? && url.nil?
          raise TurnEngineError,
            "an mcp_servers entry needs a 'name' and one of 'command' or 'url' " \
              "(got: #{entry.keys.inspect})"
        end
        raise TurnEngineError,
          "mcp_servers entry '#{name}' has both 'command' and 'url'" if command && url

        if command
          # An env value must be a string when it reaches the subprocess spawn.
          {
            name:,
            enabled:,
            command:,
            args: Array(entry[:args]).map(&:to_s),
            # A disabled server's env never reaches a spawn, so its ${VAR} must
            # not have to resolve: "off for now" usually means the credential is
            # not configured either, and raising here killed the whole run.
            env: stringified(entry[:env], expand: enabled)
          }
        else
          {
            name:,
            enabled:,
            url: ConfigScalar.require_http_url("mcp_servers entry '#{name}'", url),
            headers: stringified(entry[:headers], expand: enabled)
          }
        end
      end
    end

    def normalize_mcp_images(val)
      ConfigScalar.normalize_mcp_images(val, MCP_IMAGE_LIMIT_DEFAULTS)
    end

    def require_name(entry)
      name = ConfigScalar.nonblank(entry[:name])
      raise TurnEngineError, "an mcp_servers entry needs a 'name'" if name.nil?

      name
    end

    # A quoted "false" is refused rather than coerced. !!-style coercion would read
    # the STRING "false" as true, so the one direction a mistake matters - the user
    # believes a server is off and it runs anyway - would fail silently.
    def require_enabled(entry, name)
      return true unless entry.key?(:enabled)

      value = entry[:enabled]
      return value if value == true || value == false

      raise TurnEngineError,
        "mcp_servers entry '#{name}' has an 'enabled' that is not true or false " \
          "(got: #{value.inspect})"
    end

    # A non-Hash is treated as empty; keys and values are stringified because they reach HTTP
    # headers / the subprocess environment, which hold strings.
    # expand: false keeps ${VAR} literal. Only a DISABLED entry asks for that -
    # its values are never sent, so a missing variable is not an error, and the
    # entry re-expands on the config load that turns it back on.
    def stringified(val, expand: true)
      return {} unless val.is_a?(Hash)

      val.transform_keys(&:to_s).transform_values do |v|
        expand ? ConfigScalar.expand_env(v.to_s, "an mcp_servers value") : v.to_s
      end
    end

    # Normalize each protected_dirs entry to a workdir-relative dir. A blank entry is dropped;
    # a trailing slash is trimmed so a config 'local/' still matches the exact-prefix shape FileList applies.
    def normalize_protected_dirs(list)
      list.map { |entry| ConfigScalar.nonblank(entry)&.sub(%r{/\z}, "") }.compact
    end

    # The 'sub_agents.models' map (#630): normalize to a symbol-keyed hash of the
    # types actually configured, dropping blank ids. An unknown TYPE key raises - a
    # typo there would silently route nothing and read as "my cheap explore model is
    # set" when it is not. The profile id VALUE is not checked here; it is resolved
    # where the sub-agent is built (and falls back to the run profile with a warning
    # when it names no configured profile).
    def normalize_sub_agent_models(val)
      return {} if val.nil?
      raise TurnEngineError,
        "'sub_agents.models' must be a mapping of sub-agent type to profile id" unless
        val.is_a?(Hash)

      models = {}
      val.each do |key, id|
        type = key.to_sym
        unless SUB_AGENT_MODEL_TYPES.include?(type)
          raise TurnEngineError,
            "unknown sub-agent type '#{key}' in 'sub_agents.models' " \
              "(known: #{SUB_AGENT_MODEL_TYPES.join(', ')})"
        end
        ident = ConfigScalar.nonblank(id)
        models[type] = ident unless ident.nil?
      end
      models
    end

    # The 'sub_agents.limits' map (issue #622): per-type round budget, keyed on the
    # SAME type axis as 'models' (explore / spawn / default). Each value is a small
    # mapping of max_iterations / max_findings. An unknown TYPE key raises (a typo
    # would silently bound nothing). A kind with no entry, or a missing key within
    # one, is left nil and falls through to SubAgent's built-in default at build
    # time - the limits are a cap, not a thing that must be named to work.
    def normalize_sub_agent_limits(val)
      return {} if val.nil?
      raise TurnEngineError,
        "'sub_agents.limits' must be a mapping of sub-agent type to its limits" unless
        val.is_a?(Hash)

      limits = {}
      val.each do |key, entry|
        type = key.to_sym
        unless SUB_AGENT_MODEL_TYPES.include?(type)
          raise TurnEngineError,
            "unknown sub-agent type '#{key}' in 'sub_agents.limits' " \
              "(known: #{SUB_AGENT_MODEL_TYPES.join(', ')})"
        end
        raise TurnEngineError,
          "'sub_agents.limits.#{key}' must be a mapping" unless entry.is_a?(Hash)

        budget = {
          max_iterations: ConfigScalar.int_or_nil(entry[:max_iterations]),
          max_findings: ConfigScalar.int_or_nil(entry[:max_findings])
        }.compact
        limits[type] = budget unless budget.empty?
      end
      limits
    end

    # The 'sub_agents.params' map (issue #714): per-type LLM parameter overrides
    # on the SAME type axis as 'models' (explore / spawn / default). Each value
    # is a small parameter mapping keyed by the /param names; an unknown TYPE key
    # or an unknown PARAMETER key raises (either typo would silently change
    # nothing). Values stay as written (scalars); ParamOverrides parses and
    # validates them where the sub-agent is built.
    def normalize_sub_agent_params(val)
      return {} if val.nil?
      raise TurnEngineError,
        "'sub_agents.params' must be a mapping of sub-agent type to its " \
          "parameter overrides" unless val.is_a?(Hash)

      params = {}
      val.each do |key, entry|
        type = key.to_sym
        unless SUB_AGENT_MODEL_TYPES.include?(type)
          raise TurnEngineError,
            "unknown sub-agent type '#{key}' in 'sub_agents.params' " \
              "(known: #{SUB_AGENT_MODEL_TYPES.join(', ')})"
        end
        raise TurnEngineError,
          "'sub_agents.params.#{key}' must be a mapping" unless entry.is_a?(Hash)

        overrides = {}
        entry.each do |param, value|
          name = param.to_sym
          unless ParamOverrides::PARAM_KEYS.key?(name)
            raise TurnEngineError,
              "unknown parameter '#{param}' in 'sub_agents.params.#{key}' " \
                "(adjustable: #{ParamOverrides::PARAM_KEYS.keys.join(', ')})"
          end
          next if value.nil?
          unless value.is_a?(String) || value.is_a?(Numeric)
            raise TurnEngineError,
              "'sub_agents.params.#{key}.#{name}' must be a scalar value"
          end
          overrides[name] = value
        end
        params[type] = overrides unless overrides.empty?
      end
      params
    end

    # command_safety_auto_approve accepts the enum or a legacy boolean. An unrecognised value is
    # a config error rather than a silent fallback: a posture that quietly became manual would
    # read as "my relaxation is on", and the reverse would quietly relax the disaster floor.
    def command_safety_mode(val)
      return SAFETY_MODES["manual"] if val.nil? || val == false
      return SAFETY_MODES["safe"] if val == true

      mode = SAFETY_MODES[val.to_s.strip.downcase]
      return mode if mode

      raise TurnEngineError,
        "command_safety_auto_approve must be one of " \
          "#{SAFETY_MODES.keys.join(', ')} (or true/false), got: #{val.inspect}"
    end

    private_class_method :require_name, :stringified
  end
end
