# frozen_string_literal: true

require "yaml"
require "fileutils"

require_relative "engine_error"

# Config FILE PARSING: file discovery, YAML parse and the default-template
# write - the raw symbol-keyed hash and nothing else. The typed entity
# (HarnessConfig) and the resolution pipeline (ConfigResolver) sit on top; the
# precedence CLI flag > config file > built-in default is theirs, not this.
module ConfigLoader
  HARNESS_DIR = ".harness"

  # The user home is the default place for configuration; a repo .harness/config.yml is
  # only an override for that project. The old install-dir tier is not part of the lookup
  # (HARNESS_CONFIG or -c covers that special case).
  HOME_CONFIG_DIR = File.join(".config", "harness")

  # The config template lives in the repo (config/config.example.yml), not embedded here:
  # single source for both the committed example and what a first run writes to the home config.
  TEMPLATE_FILE = File.expand_path("../config/config.example.yml", __dir__)

  # The user-home config file. Computed per call rather than a constant so the home
  # directory can be resolved (and stubbed) at run time.
  def self.home_config_path
    File.join(Dir.home, HOME_CONFIG_DIR, "config.yml")
  end

  # Load from the first existing file among the candidates. When none exists, a default
  # template is written to the user home config: the project's .harness dir holds session
  # state only, so a per-project config is an override the user creates deliberately.
  # Best-effort: if that location cannot be written, loading continues with built-in defaults.
  # An explicitly given config path (-c) that does not exist is NOT auto-created - a user error.
  # Returns the raw hash ({} when no file exists); the caller builds the entity from it.
  def self.load(cli_path, workdir)
    path = find_file(cli_path, workdir)
    if path.nil?
      # Only auto-create when the user did not explicitly point at a file.
      write_default_template(home_config_path) if cli_path.nil?
      return {}
    end

    parse(path)
  end

  # Write the default template to path (creating parent directories). Writes
  # unconditionally: callers must only invoke it when no config file exists.
  # Returns true when written.
  def self.write_default_template(path)
    return false unless File.file?(TEMPLATE_FILE)

    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, File.read(TEMPLATE_FILE))
    true
  rescue Errno::ENOENT
    warn "  [config] template #{TEMPLATE_FILE} is missing - no config written"
    false
  rescue SystemCallError => e
    warn "  [config] could not write default config to #{path}: #{e.message}"
    false
  end

  # Candidate config file paths, in priority order. The first existing one wins.
  def self.default_paths(workdir)
    paths = []
    paths << ENV["HARNESS_CONFIG"] if ENV["HARNESS_CONFIG"]
    paths << File.join(workdir, HARNESS_DIR, "config.yml") if workdir
    paths << home_config_path
    paths
  end

  # Find the first existing config file among cli_path + the default paths.
  def self.find_file(cli_path, workdir)
    candidates = []
    candidates << cli_path if cli_path
    candidates.concat(default_paths(workdir))
    candidates.each do |p|
      return p if File.file?(p)
    end
    nil
  end

  # Parse a YAML config file into a plain hash with symbol keys. Symbolizing once at parse
  # time means every accessor works with symbol keys at every nesting level.
  def self.parse(path)
    YAML.safe_load(File.read(path), symbolize_names: true) || {}
  rescue Psych::SyntaxError => e
    raise EngineError, "invalid config file #{path}: #{e.message}"
  end
end
