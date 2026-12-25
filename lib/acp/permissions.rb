# frozen_string_literal: true

require_relative "../ui/dialog"
require_relative "updates"

module Acp
  # One harness dialog -> one `session/request_permission`, and the client's
  # outcome back to the answer the dialog's caller expects.
  #
  # The DIALOG is the mapping, not its values: an option's value is whatever its
  # producer chose (:allow, {always_allow: host}, a grant scope), so the bridge
  # keeps the dialog and hands back `options[i].value` for the option the client
  # picked. Only the shape crosses the wire.
  #
  # What a single-choice consent cannot carry is REFUSED, not mangled: a typed
  # answer or several picks at once have no PermissionOption form, so those
  # dialogs are declined as before and the log says which kind. A v1
  # PermissionOption also carries no description, so an option's scope note
  # stays in the run's log rather than reaching the client.
  module Permissions
    # The option kinds a v1 client understands. `kind` is a UI hint only: the
    # harness owns every remembered decision (its allowlist, its grants).
    ALLOW_ONCE     = "allow_once"
    ALLOW_ALWAYS   = "allow_always"
    REJECT_ONCE    = "reject_once"

    class << self
      # A dialog this mapping can represent: single choice, no typed answer.
      def representable?(dialog)
        dialog.is_a?(UI::Dialog) && !dialog.free_text && !dialog.multi_select
      end

      # +open_call+ is the tool call this turn already reported as in progress
      # ({id:, name:}) or nil: the permission names it, so the client links the
      # prompt to the call that is waiting instead of showing a second one.
      def params_for(session_id, dialog, open_call: nil)
        {
          sessionId: session_id,
          toolCall: tool_call_for(dialog, open_call),
          options: dialog.options.each_with_index.map { |opt, i| option_for(opt, i) }
        }
      end

      # The client's decision as the dialog's own answer value. +result+ is what
      # the transport got back: the response's `result` member, whose `outcome`
      # is either {outcome: "cancelled"} or {outcome: "selected", optionId:}.
      #
      # A cancelled turn is a real decline (CANCEL_VALUE). A nil/malformed result,
      # an outcome we do not understand and an option we never offered are CLIENT
      # failures (CLIENT_FAILURE): the dialog could not be answered, so the user
      # may never have seen it. Neither is ever an approval, which is both the
      # spec's rule and the safe one.
      def value_for(dialog, result)
        # A nil or malformed result is a transport failure, not a decision.
        return UI::Dialog::CLIENT_FAILURE unless result.is_a?(Hash)

        outcome = result["outcome"]
        return UI::Dialog::CLIENT_FAILURE unless outcome.is_a?(Hash)

        case outcome["outcome"]
        when "cancelled"
          # The client cancelled the request: a real user-side decline.
          UI::Dialog::CANCEL_VALUE
        when "selected"
          index = offered_index(dialog, outcome["optionId"])
          # An optionId we never offered is a client we cannot map, not a choice.
          index.nil? ? UI::Dialog::CLIENT_FAILURE : dialog.options[index].value
        else
          UI::Dialog::CLIENT_FAILURE
        end
      end

      def option_for(option, index)
        { optionId: option_id(index), name: option.title, kind: kind_for(option) }
      end

      def kind_for(option)
        return REJECT_ONCE if option.value == UI::Dialog::CANCEL_VALUE
        return ALLOW_ALWAYS if standing_grant?(option.value)

        ALLOW_ONCE
      end

      # The two producers that remember a choice mark it in the VALUE: a saved
      # allowlist prefix or a saved host. Keyed on the value, never on the title.
      def standing_grant?(value)
        value.is_a?(Hash) && value.key?(:always_allow)
      end

      def tool_call_for(dialog, open_call)
        call = {
          toolCallId: (open_call && open_call[:id]) || "permission-request",
          title: dialog.title,
          kind: call_kind(open_call),
          status: "pending"
        }
        call[:name] = open_call[:name] if open_call
        notes = content_for(dialog)
        call[:content] = notes unless notes.empty?
        call
      end

      # The dialog's note lines, which is where a producer states WHY it is asking
      # (the purpose, the outside-the-workdir warning, the denylist verdict).
      def content_for(dialog)
        lines = dialog.notes.map { |note| note.text.to_s.strip }.reject(&:empty?)
        return [] if lines.empty?

        body = lines.join("\n\n")
        [{ type: "content", content: { type: "text", text: body } }]
      end

      def call_kind(open_call)
        return "other" if open_call.nil?

        Updates::KINDS.fetch(open_call[:name].to_s, "other")
      end

      def offered_index(dialog, id)
        return nil unless id.is_a?(String) && id.start_with?("option-")

        digits = id.delete_prefix("option-")
        return nil unless digits.match?(/\A\d+\z/)

        index = digits.to_i
        index if index < dialog.options.size
      end

      def option_id(index)
        "option-#{index}"
      end
    end
  end
end
