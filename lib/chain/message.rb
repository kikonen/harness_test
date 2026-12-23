# frozen_string_literal: true

module Chain
  # One entry of the conversation (#803). Five shapes, one class each - system.rb,
  # user.rb, assistant.rb, tool_call.rb, tool_result.rb - and each one owns its
  # role, checks what it is given, and knows the key order it is saved in.
  #
  # +content+ is optional everywhere: an assistant tool-call turn carries none, and
  # a saved entry from an older harness may have none at all. What is NOT optional
  # is the shape - a tool result must name the call it answers, and an entry may
  # not carry another role's key.
  class Message
    # Every key an entry may carry. A key from an older save that no builder writes
    # any more is kept in #extras and re-emitted, so resuming an old session cannot
    # silently drop part of its conversation.
    KEYS = %i[role content tool_calls tool_call_id images reasoning].freeze

    NO_EXTRAS = {}.freeze

    attr_reader :role, :extras

    class << self
      # A parsed entry - messages.json, or a file an older harness wrote - becomes a
      # Message HERE, which is where a malformed one raises instead of turning into
      # a nil at some reader three files later.
      def from_h(hash)
        klass = class_for(hash[:role], hash[:tool_calls])
        own   = klass::FIELDS
        clash = (hash.keys - own - [:role]) & (KEYS - [:role])
        unless clash.empty?
          raise ArgumentError, "a #{klass::ROLE} chain entry carries #{clash.join(', ')}"
        end

        klass.new(**hash.slice(*own), extras: hash.except(:role, *own))
      end

      # What the chain stores: a Message, or a Hash coerced into one. Frozen either
      # way - the entry is immutable, which is what makes #to_a safe to hand out.
      def coerce(message)
        (message.is_a?(Message) ? message : from_h(message)).freeze
      end

      private

      # The role decides the shape, and a tool-call turn is told from a final answer
      # by the calls it carries - the two are sibling shapes, not a hierarchy.
      def class_for(role, tool_calls)
        case role
        when "system"    then System
        when "user"      then User
        when "assistant" then tool_calls.nil? ? Assistant : ToolCall
        when "tool"      then ToolResult
        else raise ArgumentError, "chain entry with an unknown role: #{role.inspect}"
        end
      end
    end

    def initialize(role, extras)
      @role   = role
      @extras = deep_freeze(extras)
    end

    def ==(other)
      other.class == self.class && other.to_h == to_h
    end
    alias eql? ==

    # Every entry answers all five, so a reader that does not know the shape still
    # cannot get a nil by misspelling a key - it asks for a method instead.
    def content      = nil
    def tool_calls   = nil
    def tool_call_id = nil
    def images       = nil
    def reasoning    = nil

    # A committed chain is text state: the images the model has already seen go.
    def without_images
      self
    end

    private

    # Freeze a payload all the way DOWN: a mutable :tool_calls array inside a frozen
    # message would still be a way for a reader to edit the conversation (#802).
    def deep_freeze(value)
      case value
      when Hash then value.each_value { |v| deep_freeze(v) }.freeze
      when Array then value.each { |v| deep_freeze(v) }.freeze
      when String then value.freeze
      else value
      end
    end
  end
end
