# frozen_string_literal: true

require_relative "chain"
require_relative "output_budget"

# The soft tier of context management (issue #869). The write-time byte budget
# bounds a NEW tool result and compaction summarizes the WHOLE conversation at
# the wall; neither reclaims ONE old entry, so a session that read ten large
# files carries ten previews for its whole life. This evicts the stale ones:
# an old tool result whose full text is already spilled to disk can carry a
# pointer instead of its body.
#
# A pruned body is gone from the model's view, so the replacement names where
# the full text is (the recovery routes are the ones the spill notice already
# offers). An entry whose spill file the keep-window already removed is NOT
# evictable: its preview is the only copy left.
#
# This is the POLICY half only - which entries qualify and what replaces them.
# The rewrite and the measurement invalidation live in Session, and the firing
# point in SessionManager: a mid-chain REPLACE breaks the server's prompt
# prefix from the evicted entry on, so the caller fires this ONLY where the
# blunt compaction would fire, and batches every eligible entry into ONE
# replace per pass (one cache break per pass, not one per entry).
class SpillReclaimer
  # Previews kept verbatim, newest first: the results a turn just read are the
  # ones it is most likely to still need in full.
  KEEP = 5

  def initialize(result_spill:, keep: KEEP)
    @result_spill = result_spill
    @keep         = keep.to_i
  end

  # Chain index => replacement content for every evictable entry. The caller
  # hands the hash to Session#prune_spilled_results, which does the REPLACE and
  # invalidates the measurements - the two are one operation there.
  def slots(messages)
    found = []
    messages.each_with_index do |msg, index|
      next unless msg.is_a?(Chain::ToolResult)

      path = OutputBudget.spill_path_in(msg.content)
      found << [index, path] if path && alive?(path)
    end
    evictable(found).to_h { |index, path| [index, note_for(path)] }
  end

  private

  # All but the newest @keep spilled entries (chain order is oldest first).
  def evictable(found)
    found.first([found.size - @keep, 0].max)
  end

  # A path outside this job's spill dir fails covers?, and a file the spill
  # window already removed is gone - either way the preview points at nothing,
  # so it stays.
  def alive?(path)
    @result_spill.covers?(path) && !@result_spill.pruned?(path)
  end

  # The replacement body: what went, where the full text is, and how to get it
  # back. Naming the path is the whole point - a spill is only reachable while
  # the conversation names it (ResultSpill), and both routes below are the ones
  # the spill notice already offers (file.read asks the owner, the shell pipes
  # head/tail).
  def note_for(path)
    "... (context reclaimed: this result's body was evicted from the " \
      "conversation; the full text is saved at #{path} - read it back with " \
      "file.read, or pipe it through head or tail via the shell)"
  end
end
