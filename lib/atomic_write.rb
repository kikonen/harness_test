# frozen_string_literal: true

require "fileutils"
require_relative "error_text"

# How this harness writes a SESSION record file: a job's messages.json /
# session.json (#881) and the system's system.json / job.json / replay.json
# (#886), and the consent lists allowed_commands.yml / shell_commands.yml /
# allowed_hosts.yml (#893). Not yet every file the harness writes - a compaction
# trace still goes out with a bare File.write. `File.write` TRUNCATES before it
# writes, so a kill inside that window leaves a PARTIAL file, and the readers
# parse whatever exists (#chain_under, #read_system, #parse_json): a partial
# record is a raise on resume, or a session that vanishes from /sessions in
# silence, or a consent list that reads as "no grants". A temp beside the target
# plus one rename has no such window: the target is always complete, never absent.
#
# The temp name is DETERMINISTIC because nothing prunes a stray where these live
# (a session or job dir, or .harness/), so a unique name per write would leave
# strays nothing collects; a fixed name means the next write overwrites the one a
# kill left. That assumes ONE owner per path, and nothing here flocks: the session
# files have it by construction (the main thread, or one SessionManager's
# @save_lock, #822), while two allowlist instances can share a path - the same
# residual as their read-modify-write, not a new one.
#
# A stray is invisible to every reader: each names its own file exactly, and
# nothing globs `*` over a session, job or .harness/ dir. No fsync - this buys a
# process kill, not a power loss.
# Rationale and the measured states, for the SESSION records:
# doc/session_layers_design.md. The consent lists have no measured states.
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
