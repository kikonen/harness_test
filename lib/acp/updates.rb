# frozen_string_literal: true

module Acp
  # The harness event stream -> ACP session/update payloads. The bridge owns the
  # turn; this owns the translation and the little state it needs: which tool
  # call an event closes, and which chunk kinds the turn has already sent, so
  # the answer is never shown twice (once as the rounds' chunks, once at the end).
  #
  #   :tool_call start -> tool_call        (in_progress)
  #   :tool_call end   -> tool_call_update (completed / failed + the result)
  #   :response        -> agent_message_chunk
  #   :plan            -> agent_thought_chunk
  #   :done            -> close what is open, then the answer if no round sent one
  #
  # Tool input is deliberately NOT forwarded (rawInput): an argument bag can hold
  # a whole file or a credential, and the client learns nothing it cannot see in
  # the run's own log.
  class Updates
    BREAK = "\n\n"

    # The client picks its icon and wording from the kind, so the map is by the
    # tool's own name; anything unmapped is "other".
    KINDS = {
      "file.read" => "read",
      "file.list" => "read",
      "file.info" => "read",
      "file.image" => "read",
      "memory.read" => "read",
      "plan.read" => "read",
      "skills.read" => "read",
      "git.diff" => "read",
      "git.log" => "read",
      "git.status" => "read",
      "git.show" => "read",
      "file.search" => "search",
      "git.grep" => "search",
      "plan.search" => "search",
      "sessions.search" => "search",
      "tools.search" => "search",
      "file.write" => "edit",
      "file.patch" => "edit",
      "file.touch" => "edit",
      "dir.create" => "edit",
      "git.patch" => "edit",
      "memory.add" => "edit",
      "plan.add" => "edit",
      "session.note" => "edit",
      "file.copy" => "move",
      "file.rename" => "move",
      "file.delete" => "delete",
      "dir.delete" => "delete",
      "memory.delete" => "delete",
      "plan.delete" => "delete",
      "shell.run" => "execute",
      "harness.restart" => "execute",
      "web.fetch" => "fetch"
    }.freeze

    def initialize
      @open = {}
      @seen = {}
      @seq  = 0
    end

    # One event of this job -> the session/update payloads it stands for.
    def feed(event)
      case event[:type]
      when :tool_call then tool_updates(event[:content])
      when :response then chunk("agent_message_chunk", event[:content])
      when :plan then chunk("agent_thought_chunk", event[:content])
      else []
      end
    end

    # The turn's end: every call still open is closed, then the answer itself -
    # only when no round sent text, so a turn that streamed is not repeated.
    # A CANCELLED turn closes its open calls failed: the round was cut short,
    # those calls did not complete, and an aborted round leaves their results
    # uncommitted (#764) - "completed" would assert the opposite (#806).
    def finish(result, cancelled: false)
      updates = close_open(cancelled)
      return updates if @seen.key?("agent_message_chunk")

      updates.concat(chunk("agent_message_chunk", result))
      updates
    end

    # The tool call this turn has open, as {id:, name:}, or nil. A permission
    # request names it, so the client links the prompt to the call that is
    # waiting instead of showing a second, empty one.
    def open_call
      @open.values.last
    end

    private

    def tool_updates(content)
      return [] unless content.is_a?(Hash)

      case content[:phase]
      when :start then start_call(content[:name], content[:call_id])
      when :end then close_call(content[:call_id], content[:succeeded], content[:text])
      else []
      end
    end

    def start_call(name, call_id)
      @seq += 1
      id = "tool-call-#{@seq}"
      @open[call_id] = { id:, name: name.to_s }
      [
        {
          sessionUpdate: "tool_call",
          toolCallId: id,
          title: name.to_s,
          name: name.to_s,
          kind: KINDS.fetch(name, "other"),
          status: "in_progress"
        }
      ]
    end

    # A call whose tool never answered (it died outside the runner, or the turn
    # ended mid-call) is closed: the turn IS over, and a client left showing "in
    # progress" forever reads as a hung agent. A turn that ENDED closes them
    # completed; a CANCELLED one closes them failed - the call did not succeed,
    # and that difference is exactly what the client needs (#806).
    def close_open(cancelled)
      @open.keys.flat_map { |call_id| close_call(call_id, !cancelled, nil) }
    end

    def close_call(call_id, succeeded, text)
      open = @open.delete(call_id)
      return [] if open.nil?

      update = {
        sessionUpdate: "tool_call_update",
        toolCallId: open[:id],
        status: succeeded ? "completed" : "failed"
      }
      blocks = text_content(text)
      update[:content] = blocks unless blocks.empty?
      [update]
    end

    def text_content(text)
      return [] if text.nil? || text.to_s.strip.empty?

      [{ type: "content", content: { type: "text", text: text.to_s } }]
    end

    # Rounds arrive as separate chunks, so every kind after its first carries a
    # break: without one the next round's text runs into the last.
    def chunk(session_update, text)
      text = text.to_s
      return [] if text.strip.empty?

      prefix = @seen.key?(session_update) ? BREAK : ""
      @seen[session_update] = true
      [
        {
          sessionUpdate: session_update,
          content: { type: "text", text: "#{prefix}#{text}" }
        }
      ]
    end
  end
end
