# frozen_string_literal: true

# -- Custom exceptions ----------------------------------------------------

class EngineError < StandardError; end
class LLMError < EngineError; end
class ToolLoopError < EngineError; end
