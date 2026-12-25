# frozen_string_literal: true

require_relative "../command"
require_relative "../agent_stats"

module Commands
  # /jobs - list the registry's jobs and mark the foreground one (issue #286),
  # switch which job is foreground, add a new agent, and delete one (issue #558).
  # Removal is delegated: the registry owns the live list, SystemSaver the dir.
  class JobsCommand < Command
    HELP = CommandHelp.new(
      usage: "jobs",
      summary: "List the live jobs and mark the foreground one; 'history' lists " \
        "finished jobs (only their count shows on the plain list); 'switch <id>' " \
        "makes another retained job foreground; 'add' gives the run a new agent; " \
        "'delete <id>' removes one",
      group: :session,
      forms: [
        "jobs", "jobs <id>", "jobs switch <id>", "jobs add", "jobs delete <id>",
        "jobs history"
],
      form_notes: {
        "jobs <id>" => "short form of 'switch <id>': /job 1 style switching",
        "jobs switch <id>" => "switch the foreground job to an id the registry retains",
        "jobs add [prompt]" => "add a sub-agent job built through the run's " \
          "HarnessFactory and make it foreground, so the next prompt goes to it",
        "jobs delete <id>" => "remove a job from the run and its saved dir; the " \
          "foreground job and the run's main job cannot be deleted, a running job " \
          "cannot be interrupted here",
        "jobs history" => "list finished jobs: those still retained on the live " \
          "list plus those trimmed past the cap (the oldest roll off past it)"
      },
      see_also: %w[help session replay])

    # The width of the `now` cell: the first line of a job's latest status,
    # head-cut with "..." beyond it, so the roster stays one row per job
    # whatever a command handle or a compaction message runs to (issue #746).
    NOW_CELL_WIDTH = 36

    # The width of the `mission` cell: the first line of the instruction that
    # started the job, head-cut with "..." beyond it, so a long task statement
    # cannot push the stats columns off the page.
    MISSION_CELL_WIDTH = 36

    # The list, switch and delete forms only touch registry/system state the main
    # thread owns, so they run mid-turn (the owner watches job state while a turn
    # runs). Only `add` is unsafe, and #add refuses it itself: it builds a harness
    # and drives an LLM round, which a live worker already owns.
    def self.mid_turn_safe? = true

    def handle(args)
      return emit_role(:note, "No registry - nothing to list.") if registry.nil?

      # name is nil for empty args (split of "" is []), so every test below
      # goes through to_s.
      name, arg = args.to_s.strip.split(/\s+/, 2)
      return add(arg.to_s) if name == "add"
      return delete(arg) if name == "delete"
      return switch(registry, arg) if name == "switch"
      return show_history(registry) if name == "history"
      # A bare id is the short form of a switch: /jobs 1 (or /jobs #1) reaches the
      # job the next prompt should go to without the word. Checked AFTER the words
      # so a word is never mistaken for an id.
      return switch(registry, name) if name.to_s.match?(/\A#?\d+\z/)

      show_registry(registry)
    end

    private

    def show_registry(registry)
      # The live roster is never empty: the run's main job (#0) is always present
      # and never finished while a session is live, and #delete refuses to remove
      # it, so no live-table placeholder is drawn here. (issue #618)
      emit_list(
        title: "Jobs - live (foreground marked *)",
        kind: :table,
        columns: %i[mark job kind parent status now mission model reason ctx depth],
        items: registry.jobs.reject(&:finished?).map { |job| job_row(registry, job) },
        origin: "jobs")

      # The table names the ids; this names the command that reaches a job's own
      # recorded lines, so the id and the syntax arrive together instead of from
      # memory (#752).
      emit_role(:note, "each job's own recorded lines: /replay job <id>")

      # Live roster stays lean: finished jobs are only a count here; `/jobs history`
      # lists them. (issue #618)
      count = finished_count(registry)
      return if count.zero?

      emit_role(:note, "#{count} finished job(s) in history - see /jobs history")
    end

    # /jobs history - the finished jobs, both those still retained on @jobs and
    # those trimmed past the cap into the registry's bounded history (issue #618).
    def show_history(registry)
      # Jobs still on @jobs keep their live agent, so their stats read live; jobs
      # trimmed past the cap had their harness retired, so their stats come from
      # what the history record captured at trim time (issue #618).
      kept = registry.jobs.select(&:finished?).map do |job|
        history_row(
          id: job.id,
          kind: job.kind,
          status: job.status,
          parent: parent_cell(job.requester_id),
          mission: job.mission,
          model: AgentStats.model_of(job.harness),
          reason: AgentStats.reason_of(job.harness),
          ctx: AgentStats.ctx_of(job.harness),
          depth: registry.depth_of(job))
      end
      trimmed = registry.history.map do |h|
        history_row(
          id: h.id,
          kind: h.kind,
          status: "#{h.status} (trimmed)",
          parent: parent_cell(h.requester_id),
          mission: h.mission,
          model: h.model,
          reason: h.reason,
          ctx: h.ctx,
          depth: h.depth)
      end
      emit_list(
        title: "Job history (finished jobs; oldest trimmed past the cap roll off)",
        kind: :table,
        columns: %i[job kind status parent mission model reason ctx depth],
        items: kept + trimmed,
        empty: "no job history",
        origin: "jobs")
    end

    def finished_count(registry)
      registry.jobs.count(&:finished?) + registry.history.size
    end

    # Keywords, not nine positions: mission and model are both free text, and a
    # swapped pair would read as a plausible row.
    def history_row(
      id:, kind:, status:, parent:, mission:, model:, reason:, ctx:, depth:
    )
      {
        job: "##{id}",
        kind: kind.to_s,
        status: status.to_s,
        parent:,
        mission: head_cell(mission, MISSION_CELL_WIDTH),
        model:,
        reason:,
        ctx:,
        depth:
      }
    end

    # A row is the job's identity plus what its OWN agent is running: the model
    # profile and reasoning effort (both per-Harness ModelConfig/ParamOverrides,
    # so a sub-agent on a different profile shows its own) and its context use.
    # The words match the status line (profile (effort), ctx tokens/window) so the
    # two views agree.
    def job_row(registry, job)
      harness = job.harness
      {
        mark: registry.foreground?(job.id) ? "*" : "",
        job: "##{job.id}",
        kind: job.kind.to_s,
        parent: parent_cell(job.requester_id),
        status: status_cell(job),
        now: now_cell(job),
        mission: mission_cell(job),
        model: AgentStats.model_of(harness),
        reason: AgentStats.reason_of(harness),
        ctx: AgentStats.ctx_of(harness),
        depth: registry.depth_of(job)
      }
    end

    # The parent a job points back to (the job that started it), or "-" for a job
    # with no requester (the run's main job). The id matches the `job` column, so a
    # sub-tree is read straight off the roster.
    def parent_cell(requester_id)
      requester_id.nil? ? "-" : "##{requester_id}"
    end

    # The status cell carries what the job NEEDS, not only its lifecycle: an
    # idle job whose chain ends unanswered is the one /retry heals, and a bare
    # "pending" reads the same as a healthy idle job (issue #742). The marker is
    # Job#retryable? - the command's own gate - so the roster never marks a job
    # /retry would refuse (#751): a running job's in-flight request commits or
    # fails the chain, and a finished one already delivered.
    def status_cell(job)
      return "#{job.status} (retry)" if job.retryable?

      job.status.to_s
    end

    # What the job is doing, from the status head its events already leave
    # behind: every round announces itself and command/compaction status
    # re-points the same :spinner_detail head the status line's spinner
    # reads, so while a round is live the newest message IS the job's status
    # (issue #746). A job with no live round shows "-": its head is the last
    # round's announcement, and showing it read "now" as "last done"
    # (issue #783).
    def now_cell(job)
      return "-" unless job.running?

      content = job.buffer.latest_head(:spinner_detail)&.content
      head_cell(content.is_a?(Hash) ? content[:message] : content, NOW_CELL_WIDTH)
    end

    # What the job was ASKED to do: the instruction that started it, which rides
    # on the job itself, so the roster names a peer's task even after a compaction
    # dropped the tool-call that carried it. "-" for a job nobody asked for.
    def mission_cell(job)
      head_cell(job.mission, MISSION_CELL_WIDTH)
    end

    # A one-line cell: the text's first line, head-cut with "..." beyond +width+,
    # so the roster stays one row per job whatever the text runs to.
    def head_cell(text, width)
      line = text.to_s.lines.first.to_s.strip
      return "-" if line.empty?
      return line if line.length <= width

      "#{line[0, width - 3]}..."
    end

    # Only a retained job can be made foreground: a dropped job has no buffer to
    # show, so the registry refuses an id it does not hold.
    def switch(registry, raw_id)
      shown = raw_id.to_s.strip
      return render_usage if shown.empty?

      id = shown.delete("#").to_i
      begin
        registry.foreground = id
      rescue ArgumentError => e
        return emit_role(:error, e.message.delete_prefix("error: "))
      end

      # A job can only carry the record it owns: a saved tail is written per job,
      # so handing the current job's tail to the job being switched to would move
      # one job's history into another and then save it there.
      emit_role(:note, "foreground job is now ##{registry.foreground} (buffer is active)")
    end

    # Add an agent to the run and drive it (#548). Building it is the system
    # owner's business, so the command goes through the run's HarnessFactory -
    # the same call the CLI used for the main turn, with only `kind` changed -
    # and never assembles a Harness itself. Making the new job foreground is
    # what makes it drivable: #run_direct_prompt sends the next prompt to
    # `registry.foreground_job`, so its agent runs the prompt on a worker thread
    # with the drain loop rendering it.
    def add(args)
      prompt = args.to_s.strip
      # Building a new agent and driving its first prompt is an LLM round the
      # live worker owns, so it is refused while a turn runs (the command is
      # otherwise mid-turn-safe; doc/unified_loop_design.md).
      if turn_live?
        return emit_role(:error, "/jobs add is not available while a turn is running")
      end

      # The form word is consumed, not remembered: `add sub_agent x` drives the
      # new job with x, and the switch below re-records this very line into that
      # job's buffer, so keeping the word here would store the usage twice.
      prompt = "" if prompt == "sub_agent"
      if @harness_factory.nil?
        return emit_role(:error, "No HarnessFactory - this run adds no agents.")
      end

      # No `dependencies`: those gate a job's START, and a foreground job the
      # user prompts has no gate to wait behind. `requested_by` is the link out.
      job = @harness_factory.add_harness_job(
        kind: :sub_agent,
        requested_by: registry.foreground_job)
      # The line is recorded BEFORE this job is made foreground, named as its
      # owner: the job being foregrounded is the one its saved tail is read from,
      # so a record written while some other job was foreground would land in
      # that other job's buffer and this job would save an empty one.
      registry.record_user_prompt(prompt, job:) unless prompt.empty?
      registry.foreground = job.id
      note = "job ##{job.id} (#{job.kind}) added with its own agent; " \
        "foreground job is now ##{registry.foreground}"
      emit_role(:note, note)
      show_registry(registry)
    end

    # A running job is refused: a command dispatched while idle has no handle
    # on a live worker's thread to stop it.
    def delete(raw_id)
      shown = raw_id.to_s.strip
      return render_usage if shown.empty?

      id = shown.delete("#").to_i
      target = registry.job(id)
      return emit_role(:error, "job ##{id} is not retained") if target.nil?
      if registry.foreground?(id)
        return emit_role(:error, "cannot delete the foreground job ##{id}")
      end

      # The run's main job is the anchor of the live roster: removing it would
      # leave /jobs with an empty live table and orphan the run itself, so it is
      # never deletable - even when the foreground has been switched elsewhere.
      if target.kind == :main
        msg = "job ##{id} is the run's main job; it cannot be deleted"
        return emit_role(:error, msg)
      end

      if target.running?
        return emit_role(:error, "job ##{id} is running; it cannot be interrupted here")
      end
      if @locator.nil? || system_saver.nil?
        return emit_role(:error, "No system id - a job is named by its directory.")
      end

      target.interrupt
      removed = system_saver.remove_job(id)
      re_save_running_system
      emit_role(:note, "job ##{removed} (#{target.kind}) deleted from the run")
      show_registry(registry)
    end

    # Re-save so a delete-then-quit run cannot rewrite the removed job back
    # into system.json from the live registry.
    def re_save_running_system
      return unless system_saver.job_restores.any?

      begin
        system_saver.save_run
      rescue StandardError => e
        emit_role(:warn, "job removed but the system re-save failed (#{e.message})")
      end
    end
  end
end
