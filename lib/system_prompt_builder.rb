# frozen_string_literal: true

require_relative "text_normalizer"

# The system message a job is built from (#588): the base instructions file,
# the working directory section, the project rules tail and the run-supplied
# role note, assembled in that order and measured for the verbose log (#705).
# One builder per TurnEngine, built by TurnEngine#initialize before the first
# Session; the engine's prompt verbs delegate here. The rules file is a read
# boundary: its result is the first message of every chain and a model-editable
# file, so every read normalizes before it leaves.
class SystemPromptBuilder
  DEFAULT_SYSTEM_PROMPT_FILE = File.expand_path("../config/system_prompt.txt", __dir__)

  def initialize(settings:, workdir:, logger:, role_note: nil)
    @settings  = settings
    @workdir   = workdir
    @logger    = logger
    @role_note = role_note
  end

  # What the last rules-file read had to replace (nil when clean) - a repair
  # must not be silent, so the model's prompt differs from harness.md's bytes.
  attr_reader :rules_repair_note

  def build
    base = read_system_prompt

    # The working directory rides in the system message, not in every user turn
    # (#601): it is fixed for the run, and the system message is the one channel
    # sent exactly once that survives compaction and is rebuilt on a rules
    # re-read and a resume. It names the dir the file tools resolve against.
    prompt = "#{base}\n\n#{working_directory_section}"

    rules_chars = 0
    project_file = File.join(@workdir, "harness.md")
    if File.file?(project_file)
      source  = File.read(project_file)
      content = TextNormalizer.normalize(source).strip

      @rules_repair_note = byte_repair_note(source)
      @logger.info "harness.md read: #{@rules_repair_note}" if @rules_repair_note

      unless content.empty?
        rules_chars = content.length
        prompt = "#{prompt}\n\n## Project-Specific Rules\n\n#{content}\n"
      end
    end

    full = with_role_note(prompt)
    # The manifest (#705): the size of each section plus the working directory,
    # logged instead of the multi-KB body every turn. This is the one place the
    # sections are separate, so it records them here; it never re-reads the files.
    role_chars = @role_note.to_s.strip.empty? ? 0 : @role_note.to_s.length
    parts = [
      "total #{full.length}ch",
      "base #{base.length}ch",
      "harness.md #{rules_chars}ch"
    ]
    parts << "role note #{role_chars}ch" unless role_chars.zero?
    parts << "workdir #{@workdir}"
    @manifest = "system prompt: #{parts.join(', ')}"
    full
  end

  # The compact description of the loaded system prompt for the verbose log
  # (#705) - section sizes plus the working directory, not the body. nil until
  # the first #build; reading it never re-reads the files.
  def manifest
    @manifest
  end

  private

  # A read boundary: it is the first message of every chain, so an unnormalized
  # one would raise in JSON.generate at request or save time.
  def read_system_prompt
    path = @settings.system_file
    return TextNormalizer.normalize(File.read(path)) if path && File.file?(path)

    TextNormalizer.normalize(File.read(DEFAULT_SYSTEM_PROMPT_FILE))
  end

  # Counts bytes (the assertion is about bytes); nil when the file read as
  # UTF-8 cleanly.
  def byte_repair_note(source)
    return nil if source.valid_encoding?

    bad = source.each_char.count { |c| !c.valid_encoding? }
    return nil if bad.zero?

    label = bad == 1 ? "1 invalid byte" : "#{bad} invalid bytes"
    "#{label} replaced - harness.md is not valid UTF-8"
  end

  # The run-supplied identity block (a sub-agent's role), appended last so it
  # reads after the base instructions that contradict it (the foreground's advice
  # to use ui.notify, for one). nil for the foreground, so its prompt is unchanged.
  def with_role_note(prompt)
    return prompt if @role_note.nil? || @role_note.to_s.strip.empty?

    "#{prompt}\n\n#{@role_note}"
  end

  # The fixed run's working directory, stated once for the model (#601).
  def working_directory_section
    "## Working Directory\n\n#{@workdir}"
  end
end
