# frozen_string_literal: true

require_relative "errors"
require_relative "permissions"
require_relative "elicitations"
require_relative "session_store"
require_relative "replay"
require_relative "updates"
require_relative "thread_name"

module Acp
  # The harness-side adapter between the protocol layer and the run. Each ACP
  # session gets its OWN harness job (a :main job with the :spawn lifecycle
  # row, so a round's :done never closes it and the same job serves the
  # session's next prompt), and a prompt turn is that job's :submit round.
  #
  # A session's state opens at session/new (#open_session) but its job is
  # built lazily at the first prompt, so a session that is never prompted -
  # a client's connectivity probe, say - costs an entry, not a harness. A
  # model chosen before the job exists waits on the entry and lands when the
  # job is built.
  #
  # ACP mode runs WITHOUT the MainLoop, so the bridge owns the registry inbox
  # while a turn is live: it ticks the registry (full record semantics, so a
  # sub-agent's answer still routes to its requester), watches its own job's
  # :done, and answers EVERY request - a worker blocked on one would hang the
  # turn forever. A dialog ACP can carry goes to the client as
  # `session/request_permission` and the client's decision becomes that
  # dialog's answer; the rest is declined.
  #
  # Turns are serialized: one prompt at a time across all sessions. The
  # registry inbox is ONE queue, and only one drain may serve it. A prompt
  # that lands while ITS OWN session's turn is live is not a turn at all but
  # a steering note for that turn (#steer), so it never waits on the lock.
  #
  # A cancel over a live turn SETTLES it (#cancel): the pending prompt is
  # answered at once and the worker runs on, its events still drained for it -
  # output included, on the session's own channel - until the round ends or
  # the next turn takes the inbox back.
  class Bridge
    # The one config option this bridge publishes: the run's model profiles,
    # as the ACP `model` category select.
    MODEL_OPTION_ID = "model"

    # How long a settled turn's worker runs before a cancel that no prompt
    # answered aborts it. The client sends its note only once the cancelled
    # prompt is answered, so the window opens with that answer: a prompt inside
    # it is the redirect (#steer), and none means a real STOP, which stops.
    CANCEL_WINDOW = 2.0

    # +request+ asks the CLIENT a question and blocks for its answer
    # (->(method, params) -> result hash); nil means there is no client to ask,
    # so every request is declined. The CLI builds it over the connection, the
    # same way the emit block reaches #prompt.
    def initialize(
      registry:, turn_engine_factory:, file_list:, logger:, request: nil,
      cancel_window: CANCEL_WINDOW
    )
      @registry = registry
      @factory  = turn_engine_factory
      @file_list = file_list
      @logger = logger
      @request = request
      @cancel_window = cancel_window
      @elicitation_form = false
      # This front end carries neither a typed answer nor several picks in a
      # dialog, so producers build the single-choice shape the permission surface
      # shows, instead of a dialog that would be declined unseen.
      UI::Dialog.capability = UI::Dialog::Capability.new(
        free_text: false, multi_select: false)
      @turn_lock     = Mutex.new
      # One drain at a time: a settled turn's worker keeps the inbox (#cancel),
      # and the next turn takes it back.
      @drain_lock    = Mutex.new
      @sessions_lock = Mutex.new
      @sessions  = {}
      @cancelled = {}
      # The durable half of the session map, off the run's locator: which run and
      # job a client's sessionId belongs to, so a restart in a NEW process can
      # find the conversation again.
      @store = SessionStore.new(locator: turn_engine_factory.locator, logger:)
    end

    # Set from the initialize request: whether the client advertised form-mode
    # elicitation, which decides if a typed-answer dialog may reach it as a form.
    def elicitation_form_supported=(value)
      @elicitation_form = value ? true : false
      # Whether a typed-answer dialog can reach this client at all is the one fact
      # a decline log cannot otherwise answer.
      @logger.info("acp: client form-mode elicitation: #{@elicitation_form}")
    end

    # Called at session/new: the session's state exists from here on (the job
    # itself is still built at the first prompt), so the client can read and
    # set config options before its first turn. Idempotent per session id.
    def open_session(session_id, cwd, mcp_servers)
      @sessions_lock.synchronize do
        @sessions[session_id] ||= open_entry(session_id, cwd, mcp_servers)
      end
    end

    # session/load: hand the conversation a client's sessionId names back to it.
    # The mapping is durable (Acp::SessionStore), so this works in the process a
    # restart spawned, where nothing is remembered but the id. The job is built
    # WITH its resume data and the whole conversation is replayed as
    # session/update entries before the answer, as the spec requires.
    def load_session(session_id, cwd, mcp_servers, &)
      loaded = @sessions_lock.synchronize { @sessions[session_id] }
      return loaded if loaded

      saved = @store.find(session_id)
      if saved.nil?
        raise Error.new(RESOURCE_NOT_FOUND, "unknown session: #{session_id}")
      end

      resume = @store.resume_data_for(saved[:session_id], saved[:job_id])
      if resume.nil?
        raise Error.new(
          RESOURCE_NOT_FOUND,
          "session #{session_id} has no saved conversation to restore")
      end

      entry = open_entry(session_id, cwd, mcp_servers)
      entry[:job] = build_job(session_id, entry, resume:)
      @sessions_lock.synchronize { @sessions[session_id] = entry }
      replay(entry[:job], &)
      entry
    end

    # The options a session offers, as ACP config-option hashes. With no
    # session id: what a NEW session would start with (the run's defaults).
    def config_options(session_id = nil)
      profiles = @factory.settings.model_profiles
      return [] if profiles.empty?

      entry = @sessions_lock.synchronize { @sessions[session_id] }
      [model_option(entry, profiles)]
    end

    # Applies one option and returns the COMPLETE option list (the spec: a
    # set_config_option answer always carries the full state). The switch
    # lands on the session's job when it exists, else on the entry until the
    # job is built.
    def set_config_option(session_id, config_id, value)
      entry = @sessions_lock.synchronize { @sessions[session_id] }
      if entry.nil?
        raise Error.new(INVALID_PARAMS, "unknown session: #{session_id}")
      end
      unless config_id == MODEL_OPTION_ID
        raise Error.new(INVALID_PARAMS, "unknown config option: #{config_id.inspect}")
      end
      unless value.is_a?(String) && @factory.settings.find_profile(value)
        raise Error.new(INVALID_PARAMS, "no such model profile: #{value.inspect}")
      end

      job = entry[:job]
      job.turn_engine.session_manager.switch_profile(value) if job
      @sessions_lock.synchronize { entry[:model] = value }
      config_options(session_id)
    end

    # A prompt is a turn when this session has none live, and a STEERING NOTE
    # when it does. The note rides the live turn's next request boundary, the
    # seam TurnRunner already claims held submits at; taking the turn lock for
    # it would serialize the note behind the very turn it redirects.
    def prompt(session_id:, cwd:, blocks:, mcp_servers: nil, &emit)
      text = blocks.filter_map { |b| b["text"] if b["type"] == "text" }.join("\n")
      live = live_turn(session_id)
      return steer(session_id, live[:job], text, live[:gap], &emit) if live

      @turn_lock.synchronize do
        entry = session_for(session_id, cwd, mcp_servers, emit)
        job = entry[:job]
        mark_turn_live(session_id, true)
        settled = false
        begin
          # Routing rides under the drain lock: the inbox is ONE queue, and a
          # settled turn's drain (#drain_orphan) has to be out of it before
          # this turn's events can be told from the ones it hands back.
          @drain_lock.synchronize do
            @registry.record_user_prompt(text, job:)
            @registry.route_input(job.id, text)
            stop = wait_turn(session_id, job, emit)
            settled = stop == :settled
            # The answer a settle owes goes out here: the client waits for it
            # before it sends the note (#cancel).
            settled ? "cancelled" : stop
          end
        ensure
          # A settled turn's round is STILL running, so its flag stays up and
          # the prompt that follows is a note for it (#steer). The drain that
          # serves the round puts the flag down when the round ends.
          mark_turn_live(session_id, false) unless settled
        end
      end
    end

    # Never takes the turn lock: the cancel arrives WHILE the turn it cancels
    # holds it, so waiting on that lock would serialize the answer behind the
    # very turn it settles.
    #
    # Over a LIVE turn the cancel SETTLES it: the pending prompt is answered
    # "cancelled" at once and the worker is left running. Answering fast is not
    # a courtesy: the client waits for this answer before it sends the message
    # that follows, so a cancel that leaves the prompt open keeps that note
    # from ever arriving and the window below would never be used. The pending
    # prompt is the turn's own or - once a note claimed the round - the note
    # waiting for it (#steer): T3 pairs the cancel with the prompt that follows
    # for EVERY mid-turn message, so either answers and the window opens.
    #
    # The worker left running is held for +cancel_window+ before it is aborted:
    # a prompt inside the window is the note this cancel was carrying (#steer),
    # and one that never comes is a real STOP, which stops.
    def cancel(session_id)
      job = nil
      hold = nil
      dropped = nil
      drain = false
      @sessions_lock.synchronize do
        entry = @sessions[session_id]
        @cancelled[session_id] = true
        job = entry && entry[:job]
        if job && entry[:turn_live]
          # The waiting note is the pending prompt: answered at once, so the
          # prompt that follows claims the round afresh instead of stranding
          # a note nobody answers.
          dropped = entry[:note_wait]
          entry[:note_wait] = nil
          entry[:settled] = true
          hold = { at: monotonic, job: }
          entry[:cancel_hold] = hold
          # One drain serves the round: a cancel over a round another drain
          # serves only opens its window, for a second drain would spin on
          # the inbox the first one still owns.
          drain = !entry[:draining]
          entry[:draining] = true if drain
        end
      end
      return if job.nil?

      if hold.nil?
        @logger.info("acp: session #{session_id} cancel aborting job ##{job.id}")
        abort_round(job)
        return
      end

      answered = dropped ? ", answered the waiting note" : ""
      @logger.info(
        "acp: session #{session_id} cancel settled the turn#{answered}; " \
          "job ##{job.id} runs on")
      dropped&.push("cancelled")
      # Both threads serve THIS session's settled round, so both are named for
      # it: the stamp is the only attribution their lines carry.
      if drain
        Thread.new do
          Thread.current.name = ThreadName.build(session_id, role: "drain")
          drain_orphan(session_id, job)
        rescue StandardError => e
          @logger.error("acp: settled drain failed: #{e.class}: #{e.message}")
        end
      end
      Thread.new do
        Thread.current.name = ThreadName.build(session_id, role: "window")
        abandon_cancel(session_id, hold)
      end
    end

    private

    # True once a cancel has settled this session's turn: #wait_turn answers
    # the pending prompt with it instead of waiting for the worker.
    def settled?(session_id)
      @sessions_lock.synchronize { !!@sessions.dig(session_id, :settled) }
    end

    # The held cancel whose window expired with no prompt arriving: the turn is
    # aborted exactly as an immediate cancel would have.
    def abandon_cancel(session_id, hold)
      sleep @cancel_window
      job = nil
      @sessions_lock.synchronize do
        entry = @sessions[session_id]
        if entry && entry[:cancel_hold].equal?(hold)
          entry.delete(:cancel_hold)
          job = entry[:job]
        end
      end
      return if job.nil?

      @logger.info("acp: session #{session_id} cancel window expired, aborting")
      abort_round(job)
      # The flag goes down AFTER the abort: the round's :done is what the drain
      # serving it waits for, and a flag dropped before that would let the drain
      # leave the event in the inbox for the next turn to read as its own end.
      mark_turn_live(session_id, false)
    end

    # Abort a job's round and force-stop it when the abort did not end it: a
    # round blocked in a C call never observes StopSignal, and a worker left
    # mid-round PARKS the next prompt into the turn the user cancelled
    # (Worker#dispatch). MainLoop#abort_turn force-stops for the console
    # (#604); this is the same shape on the ACP route (#797). The force-stop
    # ends the worker thread, so a replacement is built: the next prompt is a
    # fresh turn the way the console's MainLoop#worker rebuild makes it one.
    def abort_round(job)
      worker = job.worker
      return if worker.nil?

      worker.abort
      return unless worker.turn_live?

      @logger.info("acp: job ##{job.id} round ignored the abort; force-stopping")
      job.stop_worker
      @registry.worker_for(job)
    end

    # The live turn of THIS session right now, else nil: its job, and how long
    # the held cancel has been waiting when there is one. Read without the turn
    # lock: a note must never wait for the turn it steers.
    def live_turn(session_id)
      @sessions_lock.synchronize do
        entry = @sessions[session_id]
        next nil unless entry && entry[:turn_live]

        hold = entry.delete(:cancel_hold)
        {
          job: entry[:job],
          gap: hold ? ((monotonic - hold[:at]) * 1000).round : nil
        }
      end
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def mark_turn_live(session_id, live)
      @sessions_lock.synchronize do
        entry = @sessions[session_id]
        next unless entry

        entry[:turn_live] = live
        # A turn that ended on its own owes a held cancel nothing.
        entry.delete(:cancel_hold) unless live
      end
    end

    # The settled turn's worker still runs and still owns the inbox: a request
    # it raises blocks on its OWN reply, and its events are the run's record.
    #
    # The output goes out too: the prompt that carried the round is answered,
    # but the round runs on and what it says next is the client's to see. The
    # note that follows is the prompt waiting for it (#steer).
    def drain_orphan(session_id, job)
      @drain_lock.synchronize do
        updates = Updates.new
        loop do
          event = @registry.tick
          if event.nil?
            # The round this drain serves is over: hand the inbox back instead
            # of spinning on it.
            break unless round_expected?(session_id)

            next
          end
          if event[:type] == :__request__
            answer_request(session_id, event, updates)
            next
          end
          next if event[:job] != job.id

          if event[:type] == :done
            hand_round_end(session_id, job, event, updates)
            break
          end
          updates.feed(event).each { |update| emit_update(session_id, update) }
        end
      ensure
        # The flag goes down first: a cancel landing right here may start a
        # drain of its own, and it must not see this one still marked.
        @sessions_lock.synchronize do
          entry = @sessions[session_id]
          entry[:draining] = false if entry
        end
        # Whatever ended this drain, a round nobody expects owes no flag.
        mark_turn_live(session_id, false) unless round_expected?(session_id)
        # A note still waiting for this round is answered by the drain's own
        # end: whoever served the round, the note never waits on a dead one.
        hand_over(session_id, stop_reason(session_id))
      end
    end

    # The settled round's own end: what the mapper owes goes out on the
    # session's channel, the flag comes down so the next prompt is a turn
    # again, and the reason goes to the note that answers this round.
    def hand_round_end(session_id, job, event, updates)
      mark_turn_live(session_id, false)
      emit = ->(update) { emit_update(session_id, update) }
      hand_over(session_id, finish(session_id, job, event[:result], emit, updates))
    end

    # One update on the session's channel. A client that went away mid-round
    # loses the rest of the round, never the run.
    def emit_update(session_id, update)
      @sessions_lock.synchronize { @sessions.dig(session_id, :emit) }&.call(update)
    rescue StandardError => e
      @logger.warn("acp: session #{session_id} update dropped: #{e.class}")
    end

    # The round's end, for the note that answers it. A round nobody waits on
    # owes its reason to nobody: its prompt was answered at the cancel.
    def hand_over(session_id, stop)
      # The waiter is cleared as it is handed the reason, so a second hand-over
      # - the drain's own exit, say - owes nothing.
      wait = @sessions_lock.synchronize do
        entry = @sessions[session_id]
        next nil unless entry

        queue = entry[:note_wait]
        entry[:note_wait] = nil
        queue
      end
      wait&.push(stop)
    end

    # Whether a round is still owed service for this session: one running, or a
    # cancel still held for it. The drain serves it while either stands.
    def round_expected?(session_id)
      @sessions_lock.synchronize do
        entry = @sessions[session_id]
        !!(entry && (entry[:turn_live] || entry[:cancel_hold]))
      end
    end

    # A BARE note joins the live turn's queue and its prompt is answered AT
    # ONCE: v1's stopReason describes how a TURN ended and a note ends none, so
    # "end_turn" is the value that reads as accepted without claiming a turn;
    # holding it would leave the client asking with no way to learn the note
    # landed. v2's messageId acknowledgment is the real answer to that and is
    # out of reach here.
    #
    # +gap+ is how long the cancel this note answered had been held, logged so
    # the window can be tuned against the gaps that actually arrive.
    #
    # A note that answered a HELD cancel is the exception: the prompt that
    # carried the round is already answered, so THIS is the session's only
    # pending prompt and the round it steers runs on. It waits for that round's
    # end, so the model's answer reaches the client through a prompt it is
    # waiting on rather than as updates nobody asked for.
    def steer(session_id, job, text, gap, &emit)
      wait = wait_for_round(session_id, gap, &emit)
      @registry.record_user_prompt(text, job:)
      @registry.route_input(job.id, text)
      emit.call(sessionUpdate: "user_message_chunk", content: { type: "text", text: })
      note = gap ? " (#{gap}ms after a held cancel)" : ""
      @logger.info("acp: session #{session_id} steered job ##{job.id} mid-turn#{note}")
      return "end_turn" if wait.nil?

      wait.pop
    ensure
      release_note(session_id, wait) if wait
    end

    # The queue this note waits the round's end on, or nil when there is
    # nothing to wait for: a bare note answers at once, and a round that ended
    # before the note arrived already answered itself.
    def wait_for_round(session_id, gap, &)
      return nil if gap.nil?

      queue = Queue.new
      queue if claim_round(session_id, queue, &)
    end

    # The note becomes the round's answer-bearer: the cancelled mark is spent,
    # the round's output goes on the note's own channel from here on, and its
    # end comes to +queue+. The settled flag STAYS up: it is what answers the
    # prompt this round carried, and clearing it would send that prompt back to
    # wait for an end the note now owns.
    def claim_round(session_id, queue, &emit)
      @sessions_lock.synchronize do
        entry = @sessions[session_id]
        next false unless entry && entry[:turn_live] && entry[:note_wait].nil?

        entry[:note_wait] = queue
        entry[:emit] = emit if emit
        @cancelled[session_id] = false
        true
      end
    end

    # A note that stopped waiting owes nothing: the flag goes down with it once
    # the round it served is over.
    # The queue is named because a cancel that settled again may drop this note
    # while a NEW one claims the round in the gap - clearing whatever waits
    # then would strand the new note's prompt.
    def release_note(session_id, queue)
      @sessions_lock.synchronize do
        entry = @sessions[session_id]
        entry[:note_wait] = nil if entry && entry[:note_wait].equal?(queue)
      end
      mark_turn_live(session_id, false) unless round_expected?(session_id)
    end

    # Why a round's end reads the way it does: a cancel that settled it, or a
    # turn that ran to its end.
    def stop_reason(session_id)
      @cancelled[session_id] ? "cancelled" : "end_turn"
    end

    def session_for(session_id, cwd, mcp_servers, emit = nil)
      @sessions_lock.synchronize do
        @cancelled[session_id] = false
        entry = @sessions[session_id] ||= open_entry(session_id, cwd, mcp_servers)
        entry[:job] ||= build_job(session_id, entry)
        # A settled turn's answer is spent: the prompt after it is a turn again.
        entry[:settled] = false
        # The session's channel, kept for the drain a settle starts: the round
        # outlives the prompt that carried it.
        entry[:emit] = emit if emit
        entry
      end
    end

    # The session's state without its job: created at session/new (#open_session),
    # or at the first prompt for a bridge that was never opened.
    def open_entry(session_id, cwd, mcp_servers)
      # The cwd ACP names is honored only when it IS the run's working
      # directory: a second FileList would need its own grants and protected
      # dirs, and running an ungranted tree from a wire-supplied path is not
      # a trade this increment makes. Warn and run in the process's workdir.
      if cwd != @file_list.workdir
        @logger.warn(
          "acp: session #{session_id} cwd #{cwd} differs from the run's " \
            "workdir #{@file_list.workdir}; running in the latter")
      end
      register_mcp_servers(session_id, mcp_servers)
      {
        job: nil,
        cwd:,
        model: nil,
        turn_live: false,
        draining: false,
        cancel_hold: nil,
        settled: false,
        emit: nil,
        note_wait: nil
      }
    end

    # A job is remembered the moment it exists, before its first turn: the
    # mapping is the only way a later process finds this conversation again.
    def build_job(session_id, entry, resume: nil)
      job = @factory.add_turn_engine_job(
        kind: :main,
        launch: :spawn,
        base_file_list: @file_list,
        resume_data: resume)
      if entry[:model]
        job.turn_engine.session_manager.switch_profile(entry[:model])
        @logger.info("acp: session #{session_id} model: #{entry[:model]}")
      end
      @store.remember(session_id, job.id)
      @logger.info("acp: session #{session_id} -> job ##{job.id}")
      job
    end

    # The client's servers join the run's declared set BEFORE the job is
    # built: the registry reads the declared list at build time, and the
    # shared Mcp manager connects them (and caches by name) from then on.
    def register_mcp_servers(session_id, servers)
      return if servers.nil? || servers.empty?

      accepted = @factory.register_mcp_servers(servers)
      names = accepted.map { |s| s[:name] }.join(", ")
      suffix = names.empty? ? "" : " (#{names})"
      @logger.info(
        "acp: session #{session_id} declares " \
          "#{accepted.size} MCP server(s)#{suffix}")
    end

    def model_option(entry, profiles)
      {
        id: MODEL_OPTION_ID,
        name: "Model",
        description: "The model profile this session runs",
        category: "model",
        type: "select",
        currentValue: current_profile_id(entry),
        options: profiles.map do |profile|
          {
            value: profile.id,
            name: profile.name || profile.id,
            description: profile.model
          }
        end
      }
    end

    # The session's model: the client's last choice, else the job's live
    # profile, else the run's default.
    def current_profile_id(entry)
      return entry[:model] if entry && entry[:model]

      job = entry && entry[:job]
      return job.turn_engine.model_config.active_profile_id if job

      @factory.settings.resolved_profile_id
    end

    def wait_turn(session_id, job, emit)
      updates = Updates.new
      loop do
        # A cancel that landed mid-turn answers THIS prompt and leaves the
        # worker running; the drain it started takes over from here.
        return :settled if settled?(session_id)

        event = @registry.tick
        next if event.nil?

        # A request is answered WHATEVER job raised it: the asker blocks on its
        # OWN reply, so dropping another job's request would hang that worker
        # for the rest of the run - a sub-agent's ui.dialog, its tool's consent.
        if event[:type] == :__request__
          answer_request(session_id, event, updates)
          next
        end
        next if event[:job] != job.id

        case event[:type]
        when :done
          return finish(session_id, job, event[:result], emit, updates)
        else
          updates.feed(event).each { |update| emit.call(update) }
        end
      end
    end

    # The restored chain, replayed entry by entry. A caller with no channel to
    # replay to simply gets the session back.
    def replay(job, &emit)
      Acp::Replay.new(job.turn_engine.session.chain.to_a).updates.each do |update|
        emit.call(update)
      end
    end

    # A request is never left outstanding: the client answers it, or the turn
    # ends with a decline. Either way the worker stops blocking. A dialog a
    # permission cannot carry goes to elicitation form mode when the client
    # advertised it, and is declined otherwise.
    #
    # The asker is the job the event NAMES, not always the session's: a
    # sub-agent's worker blocks on its own reply, and the client is asked over
    # the live session's connection whatever tree the asker sits in.
    def answer_request(session_id, event, updates)
      asker = @registry.job(event[:job])
      if asker.nil?
        @logger.warn("acp: request from job ##{event[:job]} dropped (no such job)")
        return
      end

      dialog = event[:dialog]
      if permission_askable?(dialog)
        ask_via_permission(session_id, asker, dialog, updates)
      elsif elicitation_askable?(dialog)
        ask_via_elicitation(session_id, asker, dialog, updates)
      else
        decline_request(asker, event, dialog)
      end
    end

    def ask_via_permission(session_id, job, dialog, updates)
      params = Permissions.params_for(session_id, dialog, open_call: updates.open_call)
      log_offer(job, dialog)
      result = ask_client("session/request_permission", params)
      answer(job, Permissions.value_for(dialog, result))
    end

    def ask_via_elicitation(session_id, job, dialog, updates)
      params = Elicitations.params_for(
        session_id, dialog, tool_call_id: updates.open_call && updates.open_call[:id])
      log_offer(job, dialog)
      log_dropped_hatch(job, dialog)
      result = ask_client("elicitation/create", params)
      answer(job, Elicitations.value_for(dialog, result))
    end

    def answer(job, value)
      if value == UI::Dialog::CLIENT_FAILURE
        @logger.warn("acp: job ##{job.id} dialog could not be answered (client failure)")
      else
        @logger.info("acp: job ##{job.id} client answered #{value.inspect}")
      end
      # A force-stop can end the worker while the wait flag still reads: an
      # answer to a dead worker has nowhere to go (#797).
      job.worker&.respond(value) if job.awaiting?
    end

    # What was offered, in the log: a v1 PermissionOption carries no description,
    # so a producer's scope notes reach the client only through the titles.
    def log_offer(job, dialog)
      offered = dialog.options.map(&:title).join(" | ")
      @logger.info("acp: job ##{job.id} asks the client: #{head_of(dialog)}")
      @logger.info("acp: job ##{job.id} offered [#{offered}]")
    end

    # A client that cannot answer - no implementation, an error response, a
    # connection that died - is a CLIENT failure, never a failed turn: the nil
    # result maps to CLIENT_FAILURE (a denial that is not a user decision), and
    # the run goes on.
    def ask_client(method, params)
      @request.call(method, params)
    rescue StandardError => e
      @logger.warn("acp: #{method} failed: #{e.class}: #{e.message}")
      nil
    end

    # A permission request: only what a single-choice consent can carry - no typed
    # answer, no several picks at once - and a client that can be asked at all.
    def permission_askable?(dialog)
      !@request.nil? && Permissions.representable?(dialog)
    end

    # A form: a single choice (a typed answer is fine), the client advertised
    # form-mode elicitation, and a client that can be asked at all.
    def elicitation_askable?(dialog)
      !@request.nil? && @elicitation_form && Elicitations.representable?(dialog)
    end

    # A form field holds one value, so a dialog's typed-answer escape hatch does
    # not ride along; the log says it was dropped rather than losing it silently.
    def log_dropped_hatch(job, dialog)
      return unless dialog.free_text

      @logger.info(
        "acp: job ##{job.id} elicitation drops the typed-answer option (one form field)")
    end

    def head_of(dialog)
      dialog.title.to_s.split("\n").first.to_s.strip
    end

    # A consent that never reaches the user is what an operator has to be able to
    # see, so the decline names its reason.
    def decline_request(job, event, dialog)
      @logger.warn(
        "acp: job ##{job.id} request #{event[:kind]} declined " \
          "(#{decline_reason(dialog)})")
      # A decline the HARNESS made: the user never saw the dialog, so this answers
      # CLIENT_FAILURE, not Cancel - and never nil, which reads as "not denied".
      job.worker&.respond(UI::Dialog::CLIENT_FAILURE) if job.awaiting?
    end

    # What blocked the dialog, named the way the gates block it: several picks stop
    # BOTH surfaces, so they come first, and a typed answer reaching here means the
    # client advertised no form mode to carry it. The last line guards a gate that
    # changes shape.
    def decline_reason(dialog)
      return "not a dialog" unless dialog.is_a?(UI::Dialog)
      return "no client channel" if @request.nil?
      return "takes several picks" if dialog.multi_select
      return "takes a typed answer, no form elicitation" if dialog.free_text

      "no surface can carry it"
    end

    # The turn's end: what the mapper owes (the calls left open, the answer when
    # no round sent text) goes out first, then the stop reason.
    def finish(session_id, job, result, emit, updates)
      stop = stop_reason(session_id)
      # A cancelled turn's open calls did not complete: the mapper closes them
      # failed, not completed (#806).
      updates.finish(result, cancelled: stop == "cancelled")
        .each { |update| emit.call(update) }
      @logger.info("acp: job ##{job.id} turn done (#{stop})")
      stop
    end
  end
end
