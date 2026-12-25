# frozen_string_literal: true

require_relative "../ui/dialog"

module Acp
  # One harness dialog -> one `elicitation/create` (form mode), and the client's
  # answer back to the value the dialog's caller expects.
  #
  # This is the surface for a dialog a single-choice PERMISSION cannot carry -
  # one that lets the user type an answer. `session/request_permission` offers a
  # fixed set of buttons; a form asks for a value. The mapping keeps the rule
  # Permissions states: the DIALOG is the mapping, not its values, so an option's
  # own value (:allow, a grant scope) never crosses the wire - only its title does,
  # and the picked title is mapped back to that option's value here.
  #
  # What a form cannot carry is REFUSED, not mangled. Several picks at once have
  # no flat-schema form, so a multi-select dialog is left to the caller to decline.
  # And a form field holds one value, so a dialog's typed-answer escape hatch
  # ("Additional details") does not ride along: it is dropped and the log says so,
  # which is the spec's graceful fallback, not a lost answer.
  module Elicitations
    # The one form field: the picked option's title.
    ANSWER = "answer"

    class << self
      # A dialog this mapping can represent: a single choice. Unlike Permissions
      # this does NOT exclude free text - a typed answer is the point of a form.
      def representable?(dialog)
        dialog.is_a?(UI::Dialog) && !dialog.multi_select
      end

      # The `elicitation/create` params. +tool_call_id+ is the call this turn
      # already reported as in progress, when there is one: the client links the
      # question to the call that is waiting instead of showing a second one.
      def params_for(session_id, dialog, tool_call_id: nil)
        params = {
          sessionId: session_id,
          mode: "form",
          message: message_for(dialog),
          requestedSchema: schema_for(dialog)
        }
        params[:toolCallId] = tool_call_id if tool_call_id
        params
      end

      # The client's decision as the dialog's own answer value. +result+ is what
      # the transport got back: {action: "accept"|"decline"|"cancel", content:}.
      #
      # Only an accept with a content we offered maps to a value; a decline and a
      # cancel are real declines (CANCEL_VALUE). A nil/malformed result, a missing
      # field, an unknown title and an unknown action are CLIENT failures
      # (CLIENT_FAILURE). None is ever an approval, which is both the spec's rule
      # and the safe one.
      def value_for(dialog, result)
        # A nil or malformed result is a transport failure, not a decision.
        return UI::Dialog::CLIENT_FAILURE unless result.is_a?(Hash)

        case result["action"]
        when "accept"
          accepted_value(dialog, result["content"])
        when "decline", "cancel"
          # The client declined or cancelled: a real user-side decline.
          UI::Dialog::CANCEL_VALUE
        else
          UI::Dialog::CLIENT_FAILURE
        end
      end

      private

      # An accept whose content we can map to an offered option; anything else
      # (a missing field, a title we never offered) is a client failure.
      def accepted_value(dialog, content)
        return UI::Dialog::CLIENT_FAILURE unless content.is_a?(Hash)

        title = content[ANSWER]
        return UI::Dialog::CLIENT_FAILURE unless title.is_a?(String)

        offered_value(dialog, title)
      end

      # The titles the client may pick: every option except the typed-answer one,
      # which a single form field cannot carry. Cancel stays - it maps back to
      # CANCEL_VALUE like any other option.
      def offered_value(dialog, title)
        option = dialog.options.find do |opt|
          opt.title == title && opt.value != UI::Dialog::FREE_TEXT
        end
        # An accept naming a title we never offered is a client failure, not a
        # choice - the user may have picked nothing the form could carry.
        option ? option.value : UI::Dialog::CLIENT_FAILURE
      end

      def message_for(dialog)
        lines = [dialog.title.to_s.strip]
        dialog.notes.each do |note|
          text = note.text.to_s.strip
          lines << text unless text.empty?
        end
        lines.reject(&:empty?).join("\n\n")
      end

      def schema_for(dialog)
        {
          type: "object",
          properties: { ANSWER => { type: "string", enum: offered_titles(dialog) } },
          required: [ANSWER]
        }
      end

      def offered_titles(dialog)
        dialog.options
          .reject { |opt| opt.value == UI::Dialog::FREE_TEXT }
          .map(&:title)
      end
    end
  end
end
