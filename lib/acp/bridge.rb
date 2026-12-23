# frozen_string_literal: true

require_relative "errors"
require_relative "permissions"
require_relative "elicitations"
require_relative "session_store"
require_relative "replay"
require_relative "updates"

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
  # dialog's answer; the rest is declined, as before.
  #
  # Turns are serialized: one prompt at a time across all sessions. The
  # registry inbox is ONE queue, and only one drain may serve it. A prompt
  # that lands while ITS OWN session's turn is live is not a turn at all but
  # a steering note for that turn (#steer), so it never waits on the lock.
  class Bridge
    # The one config option this bridge publishes: the run's model profiles,
    # as the ACP `model` category select.
    MODEL_OPTION_ID = "model"

    # How long a cancel waits before it aborts a live turn. The client that
    # redirects sends the cancel and the prompt back to back, so a prompt inside
    # the window is that redirection and takes the steer path; a human pressing
    # STOP takes longer to type than the window, so a real cancel still aborts.
    # T3 waits 10s for an interrupted turn to end, which is the ceiling this
    # has to stay well under.
    CANCEL_WINDOW = 2.0

    # +request+ asks the CLIENT a question and blocks for its answer
    # (->(method, params) -> result hash); nil means there is no client to ask,
    # so every request is declined. The CLI builds it over the connection, the
    # same way the emit block reaches #prompt.
    def initialize(
      registry:, harness_factory:, file_list:, logger:, request: nil,
      cancel_window: CANCEL_WINDOW
    )
      @registry = registry
      @factory  = harness_factory
      @file_list = file_list
      @logger = logger
      @request = request
      @cancel_window = cancel_window
      @elicitation_form = false
      @turn_lock     = Mutex.new
      @sessions_lock = Mutex.new
      @sessions  = {}
      @cancelled = {}
      # The durable half of the session map, off the run's locator: which run and
      # job a client's sessionId belongs to, so a restart in a NEW process can
      # find the conversation again.
      @store = SessionStore.new(locator: harness_factory.locator, logger:)
    end

    # Set from the initialize request: whether the client advertised form-mode
    # elicitation, which decides if a typed-answer dialog may reach it as a form.
    def elicitation_form_supported=(value)
      @elicitation_form = value ? true : false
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
      job.harness.session_manager.switch_profile(value) if job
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
        job = session_for(session_id, cwd, mcp_servers)[:job]
        mark_turn_live(session_id, true)
        begin
          @registry.record_user_prompt(text, job:)
          @registry.route_input(job.id, text)
          wait_turn(session_id, job, emit)
        ensure
          mark_turn_live(session_id, false)
        end
      end
    end

    # Never takes the turn lock: the cancel arrives WHILE the turn it cancels
    # holds it, so waiting on that lock would serialize the abort behind the
    # very turn it stops.
    #
    # Over a LIVE turn the cancel is HELD for +cancel_window+ before it aborts:
    # the pair it arrives in is a redirect, and the prompt that follows inside
    # the window is that redirect's payload (#steer). One that arrives after the
    # window is a turn of its own, serialized behind the aborted one as before.
    def cancel(session_id)
      hold = nil
      job = nil
      @sessions_lock.synchronize do
        entry = @sessions[session_id]
        job = entry && entry[:job]
        if job && entry[:turn_live]
          hold = { at: monotonic, job: }
          entry[:cancel_hold] = hold
          Thread.new { abandon_cancel(session_id, hold) }
        else
          @cancelled[session_id] = true
          entry[:turn_live] = false if entry
        end
      end
      job.worker.abort if job && hold.nil?
    end

    private

    # The held cancel whose window expired with no prompt arriving: the turn is
    # aborted exactly as an immediate cancel would have.
    def abandon_cancel(session_id, hold)
      sleep @cancel_window
      job = nil
      @sessions_lock.synchronize do
        entry = @sessions[session_id]
        if entry && entry[:cancel_hold].equal?(hold)
          entry.delete(:cancel_hold)
          entry[:turn_live] = false
          @cancelled[session_id] = true
          job = entry[:job]
        end
      end
      return if job.nil?

      @logger.info("acp: session #{session_id} cancel window expired, aborting")
      job.worker.abort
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

    # The note joins the live turn's queue and the prompt is answered AT ONCE.
    # v1's stopReason describes how a TURN ended and a note ends none, so
    # "end_turn" is the value that reads as accepted without claiming a turn;
    # holding the response until the turn ends would leave the client asking
    # with no way to learn the note landed. v2's messageId acknowledgment is
    # the real answer to that and is out of reach here.
    #
    # +gap+ is how long the cancel this note answered had been held, logged so
    # the window can be tuned against the gaps that actually arrive.
    def steer(session_id, job, text, gap, &emit)
      @registry.record_user_prompt(text, job:)
      @registry.route_input(job.id, text)
      emit.call(sessionUpdate: "user_message_chunk", content: { type: "text", text: })
      note = gap ? " (#{gap}ms after a held cancel)" : ""
      @logger.info("acp: session #{session_id} steered job ##{job.id} mid-turn#{note}")
      "end_turn"
    end

    def session_for(session_id, cwd, mcp_servers)
      @sessions_lock.synchronize do
        @cancelled[session_id] = false
        entry = @sessions[session_id] ||= open_entry(session_id, cwd, mcp_servers)
        entry[:job] ||= build_job(session_id, entry)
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
      { job: nil, cwd:, model: nil, turn_live: false, cancel_hold: nil }
    end

    # A job is remembered the moment it exists, before its first turn: the
    # mapping is the only way a later process finds this conversation again.
    def build_job(session_id, entry, resume: nil)
      job = @factory.add_harness_job(
        kind: :main,
        launch: :spawn,
        base_file_list: @file_list,
        resume_data: resume)
      if entry[:model]
        job.harness.session_manager.switch_profile(entry[:model])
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
      return job.harness.model_config.active_profile_id if job

      @factory.settings.resolved_profile_id
    end

    def wait_turn(session_id, job, emit)
      updates = Updates.new
      loop do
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
      Acp::Replay.new(job.harness.session.chain.to_a).updates.each do |update|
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
      @logger.info("acp: job ##{job.id} client answered #{value.inspect}")
      job.worker.respond(value) if job.awaiting?
    end

    # What was offered, in the log: a v1 PermissionOption carries no description,
    # so a producer's scope notes reach the client only through the titles.
    def log_offer(job, dialog)
      offered = dialog.options.map(&:title).join(" | ")
      @logger.info("acp: job ##{job.id} asks the client: #{head_of(dialog)}")
      @logger.info("acp: job ##{job.id} offered [#{offered}]")
    end

    # A client that cannot answer - no implementation, an error response, a
    # connection that died - is a DECLINE, never a failed turn: the tool sees the
    # "not allowed" it would see on the console's Cancel, and the run goes on.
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
      # Cancel, never nil: downstream reads a nil answer as "not denied".
      job.worker.respond(UI::Dialog::CANCEL_VALUE) if job.awaiting?
    end

    def decline_reason(dialog)
      return "not a dialog" unless dialog.is_a?(UI::Dialog)
      return "takes a typed answer" if dialog.free_text
      return "takes several picks" if dialog.multi_select

      "no client channel"
    end

    # The turn's end: what the mapper owes (the calls left open, the answer when
    # no round sent text) goes out first, then the stop reason.
    def finish(session_id, job, result, emit, updates)
      updates.finish(result).each { |update| emit.call(update) }
      stop = @cancelled[session_id] ? "cancelled" : "end_turn"
      @logger.info("acp: job ##{job.id} turn done (#{stop})")
      stop
    end
  end
end
