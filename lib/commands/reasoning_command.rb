# frozen_string_literal: true

require_relative "../command"

module Commands
  # /reasoning - one word, two operations on the model's extended thinking, because
  # both are about the same text. BARE, it shows the reasoning of the last response
  # on demand (issue #98), which is otherwise only in the log file. WITH a word or a
  # count, it sets the DISPLAY posture (issue #784): how many lines of reasoning one
  # plan: entry may take, in the console and in a replay alike.
  class ReasoningCommand < Command
    HELP = CommandHelp.new(
      usage: "reasoning [on|off|<lines>|status]",
      summary: "Show the reasoning text of the last response, or set how many lines " \
        "of reasoning the console shows (saved with the session)",
      group: :session,
      forms: [
        "reasoning", "reasoning on", "reasoning off", "reasoning <lines>",
        "reasoning status"
      ],
      form_notes: {
        "reasoning" => "the reasoning of the last response, in full - the cap does " \
          "not apply to it",
        "reasoning on" => "no line cap: the default posture",
        "reasoning off" => "draw no reasoning; the entries stay recorded",
        "reasoning <lines>" => "cap each reasoning entry at that many lines",
        "reasoning status" => "show the current cap"
      },
      see_also: %w[model param])

    # The words that set the posture, to the count each sets. nil is no cap.
    POSTURE_WORDS = { "on" => nil, "off" => 0 }.freeze

    def handle(args)
      word = args.to_s.strip.downcase
      return dump if word.empty?
      return render_usage unless posture?(word)
      if settings.nil?
        return emit_role(:error, "no settings - the reasoning display cannot be set")
      end

      word == "status" ? report : set(word)
    end

    private

    # A bare number is the count form; the words are the switch form.
    def posture?(word)
      POSTURE_WORDS.key?(word) || word == "status" || word.match?(/\A\d+\z/)
    end

    def set(word)
      settings.reasoning_lines = POSTURE_WORDS.fetch(word, word.to_i)
      report
    end

    # The same shape the other output postures report: an ack naming the state, then
    # what it means and where it is kept.
    def report
      cap = settings.reasoning_lines
      emit_role(:ack, cap_label(cap))
      emit_role(:note, note_paras(cap))
    end

    def cap_label(cap)
      return "reasoning: NO CAP" if cap.nil?
      return "reasoning: OFF" if cap.zero?

      "reasoning: #{cap} LINES"
    end

    def note_paras(cap)
      paras = [cap_meaning(cap)]
      paras << "The record keeps every entry either way: /replay and the resume " \
        "redraw draw through the same cap, so setting it loses nothing."
      paras << "Saved with the session (resume keeps it); the config key is " \
        "'reasoning_lines:'."
      paras
    end

    def cap_meaning(cap)
      if cap.nil?
        return "Reasoning is drawn in full: every plan: entry shows all its lines."
      end
      if cap.zero?
        return "No reasoning is drawn: the plan: entries stay recorded, and neither " \
          "the console nor a replay shows them."
      end

      "Each plan: entry draws at most #{cap} wrapped lines - the head and the tail " \
        "when something is cut, with one line naming the rest."
    end

    # issue #98: the reasoning of the last response, which is otherwise only visible
    # in .harness/sessions/<session-id>/harness.log. Explicit because it is lengthy.
    def dump
      reasoning = foreground_harness.session.last_reasoning
      if reasoning.nil? || reasoning.strip.empty?
        emit_role(
          :note,
          "No reasoning to show yet (no response with reasoning in this session).")
        return
      end

      emit_role(:note, "Reasoning for the last response (#{reasoning.length} chars):")
      emit_role(:rule, "-" * 60)
      emit_role(:text, reasoning)
      emit_role(:rule, "-" * 60)
    end
  end
end
