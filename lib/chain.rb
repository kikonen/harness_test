# frozen_string_literal: true

# The `Chain` module namespaces the conversation: Chain::Messages is the working
# chain and its only writer (#801, frozen entry and all by #802), and one entry of
# it is a Chain::Message (#803) - five shapes, one class each, so what an entry IS
# is named in one place instead of at every reader. Each lives in its own file
# under lib/chain/, mirrored by spec/lib/chain/. This is the entry point: the
# shapes resolve each other by role, so they load as a family.
module Chain; end

require_relative "chain/message"
require_relative "chain/system"
require_relative "chain/user"
require_relative "chain/assistant"
require_relative "chain/tool_call"
require_relative "chain/tool_result"
require_relative "chain/messages"
