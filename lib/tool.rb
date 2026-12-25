# frozen_string_literal: true

require_relative "worker"

# -- Tool system ----------------------------------------------------------

class Tool
  # The verdict IS the type the drain loop renders. Names are verdict-neutral
  # because the emitters are not only tools (shell runner, grant reports).
  STATUS_TYPES = {
    ok: :status_ok,
    fail: :status_fail,
    warn: :status_warn,
    note: :status_note,
    same: :status_same,
    info: :status_info
  }.freeze

  attr_reader :name, :description, :parameters
  attr_reader :logger

  def initialize(
    name:,
    description:,
    parameters:,
    logger:
  )
    @name        = name
    @description = description
    @parameters  = parameters
    @logger = logger
  end

  # Extract the namespace from a dot-notation tool name.
  # e.g. "file.read" → "file", "ui.notify" → "ui"
  # If no dot is present, the entire name is the namespace.
  def namespace
    @name.include?(".") ? @name.split(".").first : @name
  end

  # The tool's short name within its namespace.
  # e.g. "file.read" → "read", "ui.notify" → "notify"
  def short_name
    @name.include?(".") ? @name.split(".").last : @name
  end

  def execute(args_hash)
    raise NotImplementedError, "#{self.class}#execute not implemented"
  end

  # Some models wrap a call's arguments in an extra top-level "arguments" key,
  # so the tool receives {"arguments": {...}} and its own parameters read as
  # missing. Unwrap that envelope UNLESS this tool declares an "arguments"
  # parameter of its own (then it is a real argument, not a wrapper).
  def normalize_arguments(args)
    inner = args.is_a?(Hash) ? args["arguments"] : nil
    return args unless inner.is_a?(Hash)
    return args if declares_argument?("arguments")

    inner
  end

  # True when this tool's own parameters declare the named top-level property.
  def declares_argument?(name)
    properties = @parameters[:properties] || @parameters["properties"] || {}
    properties.key?(name.to_sym) || properties.key?(name.to_s)
  end

  def self.status_type(verdict)
    STATUS_TYPES.fetch(verdict) do
      raise ArgumentError,
        "unknown status verdict #{verdict.inspect} " \
          "(available: #{STATUS_TYPES.keys.join(', ')})"
    end
  end

  # Single-thread I/O rule (issue #40): never a stream write, no worker active =
  # no-op. The label travels as the event's ORIGIN so the buffer entry alone is
  # enough to re-render the line.
  def self.push_status(label:, verdict:, message:)
    worker = Worker.current
    return nil unless worker

    type = status_type(verdict)
    worker.push_event(type:, origin: label.to_s, content: message.to_s)
  end

  # Status line of THIS tool: the label is the tool's own name.
  def status(verdict, message = "")
    self.class.push_status(label: name, verdict:, message:)
  end

  # True if a FileList#grant_access result means access was granted.
  def self.granted?(result)
    result == :granted
  end

  # Build the "access denied" error string returned to the model when the
  # user declines a grant dialog. If the user attached a short note to
  # their denial (e.g. "no, and because X") it is included verbatim so
  # the model can see the feedback and adapt instead of blindly retrying.
  # A client failure (the front end could not answer) is worded so the model
  # is not told the user decided anything.
  def self.denial_error(message, result = nil)
    if result.is_a?(Hash) && result[:client_failure]
      return "#{message} (the client could not answer - not a user decision)"
    end

    note = result.is_a?(Hash) ? result[:note] : nil
    return "#{message} (user's note: \"#{note}\")" if note

    message
  end

  def to_openai
    {
      type: "function",
      function: {
        name: @name,
        description: @description,
        parameters: @parameters
      }
    }
  end
end
