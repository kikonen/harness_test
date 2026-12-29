# frozen_string_literal: true

require_relative "../command"
require_relative "../plans"

module Commands
  # /plan - the planning posture (issue #359): the model drafts and iterates a
  # stored plan before modifying code.
  #
  # ADVISORY by the owner's decision: the mode gates NO tool. It names itself
  # with the [PLAN] badge and states the expectation in every turn's instruction.
  # Phase 2 is the mode on/off only - which stored plan is "active" is a later
  # phase. Enforcement strength and the loop: doc/planning_mode_design.md.
  class PlanCommand < Command
    HELP = CommandHelp.new(
      usage: "plan [on|off|status]",
      summary: "Toggle planning mode: draft and iterate a stored plan before " \
        "editing code",
      group: :session,
      forms: ["plan", "plan on", "plan off", "plan status"],
      see_also: %w[plans memory stream],
      form_notes: {
        "plan" => "toggle planning mode (on/off)",
        "plan on" => "set it explicitly",
        "plan off" => "set it explicitly",
        "plan status" => "show the current posture"
      })

    def handle(args)
      case args.to_s.strip.downcase
      when "status"
        report
      when "on"
        foreground_turn_engine.plan = true
        report
      when "off"
        foreground_turn_engine.plan = false
        report
      when "", "toggle"
        report(foreground_turn_engine.toggle_plan)
      else
        render_usage
      end
    end

    private

    # label defaults to the CURRENT state (used by /plan status). A nil label
    # means the posture is off - the badge only names a non-default.
    def report(label = foreground_turn_engine.plan_mode_label)
      emit_role(:ack, label || "PLANNING OFF")
      # The whole body is contiguous prose -> ONE note call, one paragraph per
      # array entry. No aligned-column block here to keep verbatim.
      paras = if foreground_turn_engine.plan?
                [
                  "Planning mode is on: draft and iterate a plan with " \
                    "plan.add before modifying code, and keep it in the durable store.",
                  "[PLAN] is tagged wherever the postures are shown: " \
                    "the spinner badge AND the idle prompt line (the same builder " \
                    "#387 unified)."
                ]
              else
                [
                  "Planning mode is off: no planning expectation is stated."
                ]
              end
      paras << "Advisory mode: no tool is refused. Enforcement " \
        "strength: doc/planning_mode_design.md."
      emit_role(:note, paras)
    end
  end
end
