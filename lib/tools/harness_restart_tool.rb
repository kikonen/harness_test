# frozen_string_literal: true

require_relative "../tool"

module Tools
  # harness.restart - the model asks to re-enter this session on the code
  # currently on disk (issue #695). Registered only when config 'restart_tool'
  # is on; the launcher (bin/harness) loops on CLI::EXIT_RELAUNCH and re-enters
  # EXACTLY this session (--resume <id>, handed over per invocation - with
  # several harnesses on one repo "the newest session" is a race, not a fact).
  # The tool only records the request: CommandHandler#exiting? ends the run
  # like /exit does, the normal save path runs first. The note argument is the
  # model's briefing for the restarted run - it rides the handoff file into
  # the restart prompt the new process posts to the model.
  class HarnessRestartTool < Tool
    def initialize(settings, logger:)
      @settings = settings
      super(
        name: "harness.restart",
        description: "End this run and relaunch the session on the code now " \
          "on disk. The session saves on the way out and is resumed " \
          "automatically; background jobs are not. Use it after pulling or " \
          "merging changes to the turn_engine itself. Leave a note for the " \
          "restarted run: what you were doing and what to do next - the " \
          "restarted session is told it was restarted and reads the note.",
        parameters: {
          type: "object",
          properties: {
            note: {
              type: "string",
              description: "Instructions for the restarted run: the task in " \
                "progress, the next step, anything to re-verify."
            }
          },
          required: []
        },
        logger:)
    end

    def execute(args)
      @settings.request_relaunch!("harness.restart", args["note"])
      "Relaunch requested. This run ends now; the session saves on the way " \
        "out and the launcher re-enters it on the current code, with your " \
        "note posted to the restarted session. If the turn_engine was not " \
        "started through bin/harness, resume it by hand: --resume the id " \
        "printed on the way out."
    end
  end
end
