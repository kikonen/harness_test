# frozen_string_literal: true

require_relative "../command"
require_relative "../queued_event"

module Commands
  # /retry - re-send the session message chain (after a failed request).
  #
  # issue #235: the re-send is an LLM round (spinner, tool loop, dialogs),
  # so it MUST run on a worker thread like any other prompt - the shared
  # #submit_turn route puts the round on the run loop's worker, where the
  # loop's drain state renders its console I/O (issue #40). Running it
  # synchronously on the main thread broke that rule: no spinner was driven
  # and any dialog blocked the console, so the log moved but the console
  # looked stuck.
  #
  # A connection failure hits every live job at once, so the retry heals
  # EVERY job whose chain ends unanswered, not just the foreground one
  # (issue #742): each other job gets its round on its own worker's queue,
  # where the worker admits it like any round. Finished and mid-round jobs
  # are skipped.
  class RetryCommand < Command
    HELP = CommandHelp.new(
      usage: "retry",
      summary: "Re-send every job's pending message chain after a failed " \
        "request. Tool work already done is kept, so each turn resumes from " \
        "exactly there",
      group: :session,
      see_also: %w[conversation session saving])

    # Drives an LLM round: #submit_turn is only legal from the idle state.
    # While a turn is live it is refused until it becomes a :retry block event
    # to the live worker (issue #286 increment 4).
    def self.mid_turn_safe? = false

    def handle(_args)
      targets = retryable_jobs
      if targets.empty?
        # Nothing to replay is not a turn error: it is the answer to the
        # request, so the command states it as its own note. Starting a round
        # only to have it raise made a plain "/retry" read as a crash, and
        # announced a "Re-sending the message chain" spinner for a round that
        # replays nothing (issue #286).
        return emit_role(
          :note,
          "nothing to retry - no job's chain ends on an unanswered request " \
            "(send a prompt first)")
      end

      shown = registry.foreground_job
      targets.each { |job| post_retry(job, shown) }
      emit_role(:note, retry_note(targets, shown)) unless targets == [shown]
    end

    private

    # The jobs /retry acts on: live (not finished, not mid-round) jobs whose
    # chain ends unanswered. A mid-round job is skipped on purpose: its
    # in-flight request either commits that chain or fails it, and a posted
    # retry would overlap a second request over the same chain.
    def retryable_jobs
      registry.jobs.select do |job|
        !job.finished? && !job.running? &&
          job.harness && job.harness.session.pending?
      end
    end

    # The foreground rides the run loop's begin_turn (the loop drains it and
    # the spinner announces it). Every other job gets its round on its OWN
    # worker's queue, where the worker admits it as a round - or, while one of
    # its own is live, as a mini-turn at a request boundary. A job without a
    # worker (a restored one) gets one built first: an event no reader ever
    # takes is the stuck shape this command exists to fix.
    def post_retry(job, shown)
      harness = job.harness
      block = -> { harness.session_manager.retry }
      if job.equal?(shown)
        submit_turn(kind: :retry, job_id: job.id, block:)
      else
        job.worker || registry.worker_for(job)
        job.event_queue.post(
          QueuedEvent.build(kind: :retry, job_id: job.id, block:))
      end
    end

    # A retry of the foreground alone stays silent (the spinner announces
    # it); any other shape names the jobs, because a background round has no
    # console of its own until its job is shown.
    def retry_note(targets, shown)
      names = targets.map do |job|
        job.equal?(shown) ? "job ##{job.id} (foreground)" : "job ##{job.id}"
      end
      "retrying #{names.join(', ')} - their chains end on an unanswered " \
        "request"
    end
  end
end
