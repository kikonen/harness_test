# frozen_string_literal: true

module Acp
  # A JSON-RPC error carrying its code (and optional data) to the transport,
  # which renders it as the response's error member.
  class Error < StandardError
    attr_reader :code, :data

    def initialize(code, message, data = nil)
      super(message)
      @code = code
      @data = data
    end
  end

  # JSON-RPC 2.0 standard codes. ACP defines no custom codes for the core
  # methods, so nothing beyond these is needed.
  PARSE_ERROR      = -32_700
  INVALID_REQUEST  = -32_600
  METHOD_NOT_FOUND = -32_601
  INVALID_PARAMS   = -32_602
  INTERNAL_ERROR   = -32_603
end
