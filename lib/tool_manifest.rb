# frozen_string_literal: true

require "yaml"

require_relative "turn_engine_error"

# Which tools an agent of a given kind is GIVEN (issue #286).
#
# A manifest entry is either the shorthand FULL ("every tool") or a LIST OF
# PATTERNS. A pattern admits (or, negated, removes) tools by name:
#   file.read   an exact tool name
#   file.*      every tool in the `file` namespace (a trailing-".*" wildcard)
#   "*"         every tool (the catch-all; quote it so YAML reads a string, not an
#               alias - FULL is the usual way to say "everything")
#   mcp:*       the reserved token: every tool of EVERY MCP server this run
#               connects (server names come from the config, so no pattern list
#               can name them one by one; #687)
#   !file.write a NEGATION: drop this name/namespace/catch-all from the admitted set
# A tool is given iff it matches at least one positive pattern and no negation.
# Because an MCP server's tools are "<server>.<tool>", a kind gets a server's tools
# exactly when its patterns admit that server's namespace - so MCP availability is
# declared here, not decided in code (see #admits_namespace?, and #652).
module ToolManifest
  DEFAULT_FILE = File.expand_path("../config/tool_manifests.yml", __dir__)

  # The YAML value that means "every tool the run built".
  FULL = "full"

  # A pattern ending in this is a namespace wildcard ("file.*" -> the "file." prefix).
  WILDCARD_SUFFIX = ".*"
  # A pattern starting with this removes what the rest would admit.
  NEGATION_PREFIX = "!"
  # A bare catch-all pattern (matches every tool).
  CATCH_ALL = "*"
  # The reserved pattern that admits the tools of EVERY MCP server the run
  # connects (issue #687): a server's name comes from the config, so no pattern
  # list can name them one by one. names_for resolves it against the MCP tool
  # names the caller hands in (+mcp_names+); admits_namespace? reads it as
  # "any server", which is what the builder's connect filter asks.
  MCP_TOKEN = "mcp:*"

  class << self
    attr_accessor :file

    # The tool NAMES an agent of +kind+ is given, selected from +registry+ (which
    # already holds the run's built-ins AND any connected MCP tools). For FULL (or
    # no kind) that is the whole registry; for a pattern list it is the names the
    # patterns admit. An exact positive name the run does not have is a config
    # error (a typo would silently shrink the agent); a wildcard or negation that
    # matches nothing is allowed (a kind may name a namespace it only sometimes has).
    # +mcp_names+ are the tool names this run's MCP servers contributed (the
    # builder passes the manager's registered names): the "mcp:*" token resolves
    # against them, and without them the token admits nothing.
    def names_for(kind, registry, mcp_names: [])
      return registry.names if kind.nil? || kind == FULL

      entry = entry_for(kind)
      raise TurnEngineError,
        "no tool manifest for job kind #{kind} in #{path}" if entry.nil?

      return registry.names if entry == FULL

      positives, = split_patterns(entry)
      missing = positives.reject do |pattern|
        catch_all?(pattern) || wildcard?(pattern) || mcp_token?(pattern) ||
          registry.get(pattern)
      end
      raise TurnEngineError,
        "tool manifest #{kind} names tools the run does not have: " \
          "#{missing.join(', ')}" if missing.any?

      registry.names.select { |name| admits?(entry, name, mcp_names) }
    end

    # Whether the manifest +manifest+ (a type or kind, or FULL/nil) gives the tool
    # +name+. TurnEngineFactory derives its grants and its reach wording from this, so
    # both follow the table instead of a flag that could disagree with it.
    def admits_tool?(manifest, name)
      entry = entry_for(manifest)
      return false if entry.nil?

      admits?(entry, name)
    end

    # Whether an agent whose manifest is +manifest+ (a job kind, or FULL/nil) would
    # be given ANY tool in +namespace+ - i.e. the whole "<namespace>.<tool>" space.
    # TurnEngineFactory uses this to decide which MCP servers to connect (#652): a
    # server's tools are "<server>.<tool>", so a server whose namespace no pattern
    # admits would have every tool filtered out anyway, and connecting it (a
    # subprocess spawn + handshake) is pure waste. A kind that lists only built-in
    # namespaces therefore connects no MCP server, while a FULL kind - or one that
    # names "<server>.*", the "mcp:*" token, or "*" - does. Every +namespace+ asked
    # of this method is an MCP server name, so the token reads as plain "yes" here.
    def admits_namespace?(manifest, namespace)
      entry = entry_for(manifest)
      return true if entry == FULL || entry.nil?

      positives, negatives = split_patterns(entry)
      prefix = "#{namespace}."
      return false if negatives.any? do |p|
        catch_all?(p) || wildcard_prefix?(p, prefix) || mcp_token?(p)
      end

      positives.any? do |p|
        catch_all?(p) || wildcard_prefix?(p, prefix) || mcp_token?(p) ||
          pattern_namespace(p) == namespace
      end
    end

    def manifests
      @manifests ||= load
    end

    def path
      file || DEFAULT_FILE
    end

    private

    # Resolve a manifest value (a kind symbol/string, or FULL/nil) to its entry:
    # FULL, an array of pattern strings, or nil for a kind the file does not name.
    def entry_for(manifest)
      return FULL if manifest.nil? || manifest == FULL

      manifests[manifest.to_sym]
    end

    # Whether +entry+ (FULL or a pattern list) admits the tool name +name+.
    # +mcp_names+ lets the "mcp:*" token match the run's MCP-registered names;
    # without them the token admits nothing (admits_tool? asks built-in names).
    def admits?(entry, name, mcp_names = [])
      return true if entry == FULL

      positives, negatives = split_patterns(entry)
      return false if negatives.any? { |p| pattern_match?(p, name, mcp_names) }

      positives.any? { |p| pattern_match?(p, name, mcp_names) }
    end

    # Partition a pattern list into positive and negative patterns (negations are
    # stored without their leading marker; the marker only says which side).
    def split_patterns(entry)
      positives = []
      negatives = []
      entry.each do |pattern|
        if pattern.start_with?(NEGATION_PREFIX)
          negatives << pattern[NEGATION_PREFIX.length..]
        else
          positives << pattern
        end
      end
      [positives, negatives]
    end

    def pattern_match?(pattern, name, mcp_names)
      return true if catch_all?(pattern)
      return mcp_names.include?(name) if mcp_token?(pattern)
      return name.start_with?(pattern[0...-1]) if wildcard?(pattern)

      pattern == name
    end

    def catch_all?(pattern)
      pattern == CATCH_ALL
    end

    def wildcard?(pattern)
      pattern.end_with?(WILDCARD_SUFFIX)
    end

    def mcp_token?(pattern)
      pattern == MCP_TOKEN
    end

    # A wildcard pattern whose namespace prefix equals +prefix+ ("fs.*" matches a
    # probe prefix "fs.") - i.e. it covers that whole namespace.
    def wildcard_prefix?(pattern, prefix)
      wildcard?(pattern) && pattern[0...-1] == prefix
    end

    # The namespace an exact "<ns>.<tool>" pattern names ("file.read" -> "file");
    # nil for a wildcard or catch-all (those are matched structurally elsewhere).
    def pattern_namespace(pattern)
      return nil if pattern.include?("*")

      pattern.include?(".") ? pattern.split(".").first : pattern
    end

    def load
      return {} unless File.file?(path)

      data = YAML.safe_load(File.read(path), symbolize_names: true) || {}
      data.each_with_object({}) do |(kind, entry), out|
        out[kind.to_sym] =
          if entry == FULL
            FULL
          elsif entry.is_a?(Array)
            entry.map(&:to_s)
          else
            msg = "tool manifest #{kind} in #{path} is neither '#{FULL}' nor a list"
            raise TurnEngineError, msg
          end
      end
    rescue Psych::SyntaxError => e
      raise TurnEngineError, "invalid tool manifest file #{path}: #{e.message}"
    end
  end
end
