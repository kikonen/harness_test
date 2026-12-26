# frozen_string_literal: true

require "fileutils"
require_relative "error_text"

# The one way this harness writes a record file. `File.write` TRUNCATES before it
# writes, so a kill inside that window leaves a PARTIAL file - and every reader here
# parses whatever exists (#chain_under, #read_system, #parse_json), so a partial
# record is a raise on resume, or a session that vanishes from /sessions in silence
# (#881, #886). A temp beside the target plus one rename has no such window: the
# target is always complete and never absent.
#
# The temp name is DETERMINISTIC because nothing prunes a file inside a session or
# job dir (#557 removes job DIRS), so a unique name per write would leave strays
# nothing collects; a fixed name means the next write overwrites the one a kill left.
# A stray is invisible to every reader: the locators name their files explicitly and
# glob directories, not `*`. No fsync - this buys a process kill, not a power loss.
# Rationale and the measured states: doc/session_layers_design.md.
module AtomicWrite
  # `logger` gets one line when the atomic path is unavailable; nil says nothing.
  def self.write(path, payload, logger: nil)
    tmp = "#{path}.tmp"
    File.write(tmp, payload)
    # Only the rename is rescued. A temp write that failed has nothing to fall back
    # to, and retrying it straight at the target is the non-atomic write this module
    # exists to avoid - so that raise propagates.
    begin
      File.rename(tmp, path)
    rescue SystemCallError => e
      # Windows refuses a rename while another handle holds the destination. The line
      # names the retry, not an outcome: the direct write can be refused for the
      # same reason the rename was.
      note = "atomic write: rename refused (#{ErrorText.label(e)}), writing directly"
      logger&.warn note
      FileUtils.rm_f(tmp)
      File.write(path, payload)
    end
  end
end
