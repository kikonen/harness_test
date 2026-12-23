# frozen_string_literal: true

module Acp
  # The names the ACP layers give the threads they spawn. SessionLogger stamps a
  # log line with the calling thread's name and stamps NOTHING for a thread that
  # set none, so a thread that serves one session carries that session's id:
  # with several sessions running at once the stamp is the only thing that says
  # which session wrote a line.
  #
  # The name is SESSION-first and carries a role only where there is one, and it
  # names the session, not the job: a worker thread is already `job-<id>`
  # (Worker#start), while the threads named here are started per session and
  # serve that session's prompt. Do not "harmonise" them onto `job-`.
  module ThreadName
    PREFIX = "acp"

    # A session id arrives off the wire before anything validates it, and a
    # thread name lands inside ONE log line, so the id is bounded here: long
    # enough that any id this agent mints (a UUID) stays whole, short enough
    # that a client cannot pad a line with it.
    ID_MAX = 64

    # The name for a thread serving +session_id+, +role+ saying what it does in
    # it ("drain", "window"). No session id leaves the bare prefix: a request
    # that names no session is still this agent's.
    def self.build(session_id, role: nil)
      [PREFIX, tidy(session_id), role].compact.join("-")
    end

    # One line and bounded: whitespace would end the stamp's line early.
    def self.tidy(session_id)
      return nil unless session_id.is_a?(String)

      squashed = session_id.strip.gsub(/\s+/, "_")
      squashed.empty? ? nil : squashed[0, ID_MAX]
    end
    private_class_method :tidy
  end
end
