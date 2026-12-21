# frozen_string_literal: true

module Acp
  # Translates the `mcpServers` entries a client publishes on session/new (ACP
  # v1) into the server hashes the harness MCP config declares, so the run's
  # Mcp machinery connects to them like any config-declared server.
  #
  # Wire shapes: stdio (the default transport) is
  # {name, command, args[], env[{name, value}]}; http/sse add type:"http"|"sse"
  # and carry {url, headers[{name, value}]} instead.
  #
  # Two rules set it apart from the config path:
  # - a malformed entry is SKIPPED with a reason, never fatal: one bad entry
  #   from a client must not fail the whole session the way a config typo must;
  # - values are used LITERALLY - no ${ENV} expansion, which is a config-file
  #   rule (issue #422) and would surprise a client that sent a literal value.
  module McpServers
    HTTP_TYPES = %w[http sse].freeze

    # +list+ is the raw params value (nil, an Array, or junk). Returns
    # [servers, skipped]: the declared hashes in wire order, and one
    # {name:, reason:} per entry that could not be used.
    def self.normalize(list)
      return [[], []] unless list.is_a?(Array)

      servers = []
      skipped = []
      list.each do |entry|
        server, reason = one(entry)
        if reason
          skipped << { name: entry.is_a?(Hash) ? entry["name"] : nil, reason: }
        else
          servers << server
        end
      end
      [servers, skipped]
    end

    # One entry as a declared hash, or [nil, reason].
    def self.one(entry)
      return [nil, "not a mapping"] unless entry.is_a?(Hash)

      name = nonblank(entry["name"])
      return [nil, "needs a name"] if name.nil?

      type = entry["type"]
      if type.nil? || type == "stdio"
        stdio(entry, name)
      elsif HTTP_TYPES.include?(type)
        remote(entry, name, type)
      else
        [nil, "unknown transport type #{type.inspect}"]
      end
    end

    def self.stdio(entry, name)
      command = nonblank(entry["command"])
      return [nil, "a stdio entry needs a command"] if command.nil?

      {
        name:,
        command:,
        args: Array(entry["args"]).map(&:to_s),
        env: pairs_to_hash(entry["env"])
      }
    end

    def self.remote(entry, name, type)
      url = nonblank(entry["url"])
      if url.nil?
        return [nil, "a #{type} entry needs a url"]
      end
      unless url.start_with?("http://", "https://")
        return [nil, "a #{type} entry needs an http(s) url"]
      end

      { name:, url:, headers: pairs_to_hash(entry["headers"]) }
    end

    # The wire sends env/headers as [{name:, value:}]; the harness wants a
    # string hash. A bare hash is accepted too - some clients send that shape.
    def self.pairs_to_hash(val)
      case val
      when Hash
        val.transform_keys(&:to_s).transform_values(&:to_s)
      when Array
        val.filter_map do |pair|
          next unless pair.is_a?(Hash)

          pname = pair["name"]
          value = pair["value"]
          next if pname.nil? || value.nil?

          [pname.to_s, value.to_s]
        end.to_h
      else
        {}
      end
    end

    def self.nonblank(val)
      return nil unless val.is_a?(String)

      stripped = val.strip
      stripped.empty? ? nil : stripped
    end
    private_class_method :nonblank
  end
end
