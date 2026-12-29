# frozen_string_literal: true

# The bracketed tags the status line and the replay headers share: which job a
# turn belongs to (+N live peers), the run's posture (consent, streaming,
# plan), and the /retry hint on a job left mid-turn. Pure string builders -
# the loop draws them on the spinner and the modeline, /replay names its job
# headers with them, and any other frontend reuses the vocabulary as-is.
module Badges
  module_function

  # The spinner's badge: the job that is working then the posture tags.
  def turn_badge(job:, turn_engine: nil, peers: 0)
    tags = [job_tag(job, peers:), mode_badge(turn_engine)].compact
    tags.empty? ? nil : tags.join(" ")
  end

  # Which job a turn belongs to. EVERY job is named, main included. +N
  # (issue #680) marks how many OTHER live agents the run has, read live so
  # a peer starting or finishing reaches the next frame.
  def job_tag(job, peers: 0)
    return nil if job.nil?

    marker = peers.positive? ? " +#{peers}" : ""
    "[job #{job.id} #{job.kind}#{marker}]"
  end

  def mode_badge(turn_engine)
    return nil if turn_engine.nil?

    settings = turn_engine.settings
    tags = []
    tags << "[#{settings.command_mode_label}]" if settings.command_mode_label
    tags << "[#{settings.stream_mode_label}]" if settings.stream_mode_label
    tags << "[#{turn_engine.plan_mode_label}]" if turn_engine.plan_mode_label
    tags.empty? ? nil : tags.join(" ")
  end

  # A shown job left mid-turn - a round that failed (a lost LLM connection), an
  # interrupted turn, or a resumed job saved as interrupted - is replayable with
  # /retry. Flag it on the idle line so the user sees the retry is possible
  # instead of having to try /retry blindly (issue #671). It asks the JOB, which
  # is the one predicate /retry itself gates on (Job#retryable?): a finished or
  # mid-round job shows no hint, because the command refuses those (#751).
  def retry_badge(job)
    job&.retryable? ? "[retry?]" : nil
  end
end
