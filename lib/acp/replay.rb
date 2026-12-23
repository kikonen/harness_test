# frozen_string_literal: true

require_relative "updates"
require_relative "../chain"

module Acp
  # A saved conversation -> the session/update payloads that replay it. The spec
  # asks for the WHOLE conversation streamed before the session/load answer, so
  # this is the same translation the live turn uses, read off the chain instead
  # of off the event stream.
  #
  # The chain is Chain#to_a: Chain::Message entries with the leading system
  # message first. A user message becomes user_message_chunk, an assistant
  # message its reasoning then its text, and the tool calls it asked for open as
  # in_progress; the tool message that follows closes the call it answers.
  #
  # Tool INPUT and OUTPUT are not replayed, for the reason the live stream does
  # not forward them either: an argument bag or a result can hold a whole file or
  # a credential, and the client gains nothing the run's own log does not have.
  class Replay
    BREAK = "\n\n"

    def initialize(messages)
      @messages = Array(messages)
      @open     = {}
      @seen     = {}
      @seq      = 0
    end

    def updates
      collected = []
      @messages.each { |message| feed(message, collected) }
      collected.concat(close_open)
    end

    private

    def feed(message, out)
      return unless message.is_a?(Chain::Message)

      case message
      when Chain::Message::User then push(out, "user_message_chunk", message.content)
      # A tool-call turn IS an assistant turn that also opens calls, and the two
      # are sibling shapes rather than a hierarchy, so both are named here.
      when Chain::Message::Assistant, Chain::Message::ToolCall
        assistant(message, out)
      when Chain::Message::ToolResult then close_call(message.tool_call_id, out)
      end
    end

    def assistant(message, out)
      push(out, "agent_thought_chunk", message.reasoning)
      push(out, "agent_message_chunk", message.content)
      Array(message.tool_calls).each { |call| open_call(call, out) }
    end

    def open_call(call, out)
      name = call.is_a?(Hash) ? call.dig(:function, :name) : nil
      return if name.nil?

      @seq += 1
      id = "tool-call-#{@seq}"
      @open[call[:id]] = id
      out << {
        sessionUpdate: "tool_call",
        toolCallId: id,
        title: name.to_s,
        name: name.to_s,
        kind: Updates::KINDS.fetch(name.to_s, "other"),
        status: "in_progress"
      }
    end

    def close_call(call_id, out)
      id = @open.delete(call_id)
      return if id.nil?

      out << {
        sessionUpdate: "tool_call_update",
        toolCallId: id,
        status: "completed"
      }
    end

    # A call whose tool message never arrived (the run ended mid-call) is closed
    # completed: a client left showing "in progress" forever reads as a hung agent.
    def close_open
      closed = []
      @open.keys.each { |call_id| close_call(call_id, closed) }
      closed
    end

    def push(out, kind, text)
      update = chunk(kind, text)
      out << update unless update.nil?
    end

    # Messages arrive one chunk each, so every chunk after the first of its kind
    # carries a break: without one the next runs into the last.
    def chunk(kind, text)
      text = text.to_s
      return nil if text.strip.empty?

      prefix = @seen.key?(kind) ? BREAK : ""
      @seen[kind] = true
      { sessionUpdate: kind, content: { type: "text", text: "#{prefix}#{text}" } }
    end
  end
end
