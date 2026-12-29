# frozen_string_literal: true

require_relative "../command"

module Commands
  # /session - the SESSION's own facts: what this conversation holds (id, tag,
  # log file, message counts, prompts, pending retry, last stats). The run's
  # GLOBAL facts - model, consent, palette, pid - are /about's (issue #786:
  # one command per scope, so neither repeats the other's facts).
  class SessionCommand < Command
    HELP = CommandHelp.new(
      usage: "session",
      summary: "Show this session's facts (id, tag, log file, message counts, " \
        "prompts, whether a prompt is pending for /retry, last stats)",
      group: :session,
      see_also: %w[conversation session-clear compact ctx save retry about])

    def handle(_args)
      emit_list(
        title: nil,
        kind: :table,
        columns: %i[field value],
        # The session id, tag and log file are facts of the RUN's locator, not
        # of the conversation: the command supplies them, so Session never has
        # to know the OS process or the directory its session lives in (issue
        # #527). The log file is the session's own - it is named by the id and
        # is where the session's reasoning and events are written (issue #786).
        items: foreground_turn_engine.session.summary(
          session_id: @locator.session_id,
          tag: @locator.tag,
          log_file: @locator.relative_path(@locator.session_log_path)),
        origin: "session")
    end
  end
end
