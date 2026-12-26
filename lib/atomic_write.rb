# frozen_string_literal: true

require "fileutils"
require_relative "error_text"

# How this harness writes a SESSION record file: a job's messages.json /
# session.json (#881) and the system's system.json / job.json / replay.json
# (#886). Not yet every JSON the harness writes - a compaction trace still goes
# out with a bare File.write. `File.write` TRUNCATES before it writes, so a kill
# inside that window leaves a PARTIAL file, and the readers parse whatever exists
# (#chain_under, #read_system, #parse_json): a partial record is a raise on resume,
# or a session that vanishes from /sessions in silence. A temp beside the target
# plus one rename has no such window: the target is always complete, never absent.
#
# The temp name is DETERMINISTIC because nothing prunes a file inside a session or
# job dir (#557 removes job DIRS), so a unique name per write would leave strays
# nothing collects; a fixed name means the next write overwrites the one a kill
# left. It also assumes ONE owner per path: every writer of these files is the main
# thread or a single SessionManager's @save_lock (#822), and nothing here flocks.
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
