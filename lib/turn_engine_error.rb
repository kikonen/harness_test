# frozen_string_literal: true

# -- Custom exceptions ----------------------------------------------------

class TurnEngineError < StandardError; end
class LLMError < TurnEngineError; end
class ToolLoopError < TurnEngineError; end
