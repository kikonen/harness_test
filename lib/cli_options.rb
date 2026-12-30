# frozen_string_literal: true

require "optparse"

require_relative "config_resolver"
require_relative "engine_error"
require_relative "harness_config"
require_relative "ui"

# -- CLIOptions -----------------------------------------------------------

# Resolves the run's options from ARGV: parse the CLI flags, then hand the
# loaded config to ConfigResolver for the resolution pipeline. Precedence for
# every setting is: CLI flag > config file > built-in. Extracted from CLI so
# CLI stays about running a session and this class owns argument parsing.
class CLIOptions
  def self.parse
    new.parse
  end

  def parse
    opts = parse_argv
    resolve_workdir(opts)

    # Load the YAML config file (models, default_profile_id, compact, system).
    config = HarnessConfig.load(opts[:config_path], opts[:workdir])

    ConfigResolver.new(config).resolve(opts)
  end

  private

  # The CLI flag table. Each flag writes straight into opts; the config merge
  # happens later so a flag can win over the config file.
  def parse_argv
    opts = {}

    parser = OptionParser.new do |o|
      o.banner = "Usage: harness.rb [options]"
      o.separator("")
      o.on(
        "-c FILE",
        "--config FILE",
        "Path to the YAML config file. Lookup order: -c, $HARNESS_CONFIG, " \
          "<workdir>/.harness/config.yml, ~/.config/harness/config.yml " \
          "(issue #260). On first run the template is written to the user " \
          "home config when no config file exists yet.") do |v|
        opts[:config_path] = v
      end
      o.on("-m MODEL", "--model MODEL", "Model name (required)") { |v| opts[:model] = v }
      o.on(
        "--system-file FILE",
        "Use this file as the system prompt (overrides config / built-in)") do |v|
        opts[:system_file] = v
      end
      o.on(
        "-d DIR",
        "--workdir DIR",
        "Working directory; all file paths are relative to it") do |v|
        opts[:workdir] = v
      end
      o.on(
        "-r ID",
        "--resume ID",
        "Resume a saved session by id (see /sessions)") { |v| opts[:resume] = v }
      o.on(
        "--list-sessions",
        "List saved sessions and exit (no model needed)") { |v| opts[:list_sessions] = v }
      o.on(
        "--delete-session ID",
        "Delete one saved session by id and exit (no model needed). The whole " \
          "session directory (conversation, log, history) is removed; there is " \
          "no undo, so /sessions first to see the id (issue #279).") do |v|
        opts[:delete_session] = v
      end
      o.on(
        "--acp",
        "Run as an Agent Client Protocol (ACP) agent on stdio: JSON-RPC 2.0 " \
          "in, JSON-RPC out, nothing else on stdout (issue #756).") do
        opts[:acp] = true
      end
      o.on(
        "--relaunch-file FILE",
        "The bin/harness launcher's per-invocation relaunch handoff file " \
          "(issue #695, #727). The previous run's session id, reason and note " \
          "are read from it, and a run asked to relaunch overwrites it on its " \
          "way out. Set by the launcher; nothing else needs to pass it.") { |v|
        opts[:relaunch_file] = v
      }
      o.on(
        "--no-auto-save",
        "Disable periodic auto-save of the session at prompt boundaries " \
          "(issue #107). Overrides the config 'auto_save' key.") do
        opts[:no_auto_save] = true
      end
      o.on(
        "-v",
        "--verbose",
        "Show full prompt and raw response") { |v| opts[:verbose] = v }
      o.on(
        "-p NAME",
        "--palette NAME",
        "Output palette for rendered lines (issue #303): " \
          "#{UI::Palette.names.join(', ')}. 'none' is the same as --no-color.") do |v|
        opts[:output_palette] = v
      end
      o.on(
        "--no-color",
        "Render every line in the terminal's own color (palette 'none').") do
        opts[:output_palette] = "none"
      end
      o.on(
        "--markdown",
        "Render the assistant's answer as markdown (issue #106): headings, " \
          "bold/italic, inline code and tables get ANSI styling. Off by default.") do
        opts[:markdown] = true
      end
      o.on(
        "--markdown-width N",
        "Column basis for markdown tables (issue #106): a table is sized to " \
          "fit N columns (clamped to the terminal width). Without it the basis " \
          "is 80% of the detected terminal width (capped for prose). A percentage " \
          "(85%) is accepted as well and kept as the RAW form, because a sink with " \
          "no column count of its own can only lay out from a percentage. Only " \
          "meaningful with --markdown / 'markdown:' in the config.") do |v|
        opts[:markdown_max_width] = v.to_s.match?(/\A\d+%\z/) ? v.to_s : Integer(v)
      rescue ArgumentError, TypeError
        raise EngineError,
          "--markdown-width needs a column count or a percentage, got: #{v}"
      end
      o.on(
        "--editor CMD",
        "Command that opens an external editor for the buffer being typed " \
          "(Ctrl+G at the prompt, issue #298). Overrides the config 'editor' " \
          "key, $HARNESS_EDITOR and $EDITOR/$VISUAL.") do |v|
        opts[:editor_cli] = v
      end
      o.on("-h", "--help") { puts o; exit }
    end
    parser.parse!

    opts
  end

  # Resolve the working directory first (config discovery depends on it).
  def resolve_workdir(opts)
    opts[:workdir] ||= Dir.pwd
    opts[:workdir] = File.expand_path(opts[:workdir])

    unless File.directory?(opts[:workdir])
      raise EngineError, "working directory does not exist: #{opts[:workdir]}"
    end
  end
end
