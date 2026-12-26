# Context reclaim (the soft tier) - issue #869

The context budget is managed at two ends and nothing in the middle. AT WRITE time the byte
budget (`doc/tool_output_budget_design.md`) bounds each NEW tool result and files the full text
to disk (`ResultSpill`). AT THE WALL compaction (`lib/compactor.rb`) replaces the whole
conversation with a summary. Neither reclaims ONE old entry: a session that read ten large files
carries all ten previews (~100 KB each) for its whole life.

## Mechanism

- `SpillReclaimer` (policy): a `Chain::ToolResult` is evictable when its content matches the
  spill notice (`OutputBudget.spill_path_in`), the named file still exists
  (`ResultSpill#covers?` and not `pruned?` - a removed spill leaves the preview the only copy),
  and it is older than the newest `KEEP` (5) spilled results. The replacement note names the
  spill path and the read-back routes (`file.read` asks the owner; the shell pipes head/tail).
- `Session#prune_spilled_results` (mechanism): entries are FROZEN, so pruning is a REPLACE (the
  `strip_images` shape). Each replaced entry keeps its `tool_call_id`, so every call stays
  answered and the chain stays sendable. The rewrite and `Session#invalidate_context_measurement`
  are ONE operation: the last server measurement and the frozen token anchor describe the
  PRE-prune chain, and leaving either would make `context_current` report the size the reclaim
  was meant to drop - the trigger would never see the reclaimed space.
- `SessionManager#reclaim_spilled_previews` (wiring): fires at the in-loop iteration head
  (`check_inloop_compaction`), where the blunt compaction would fire. Best-effort: a failure
  logs and returns 0, and the compaction runs right after.

## Prompt-cache cost (why it must not fire eagerly)

A mid-chain REPLACE breaks the server's prompt prefix from the evicted entry on: the next request
re-processes from there. Two invariants keep this from being a NEW cost:

1. The tier fires ONLY where the blunt compaction fires (the trigger is already over).
   Compaction rewrites from message 0 and still pays a forked summary request, so at the wall the
   cache break is paid either way; the reclaim never ADDS a break, it makes the next one come
   later.
2. One pass batches every eligible entry into ONE replace - one cache break per pass, not one per
   entry - and skips the compaction only when the eviction brought the estimate under the trigger
   (a pass that buys no real headroom must not trade a summary for a short cache-break cycle).
   The skip compares a chars/4 ESTIMATE - the rewrite invalidates the server measurement - against
   the measured-scale trigger, so it demands `RECLAIM_SKIP_HEADROOM` (1.5x) clearance: chars/4 can
   read tens of percent low on code-heavy text; a wrongly skipped compaction rides on to the
   context-exceeded backstop, a wrongly compacted one costs only one summary request.

Do NOT wire this below the trigger: that would break the cache on requests the server would have
cache-hit.

## Trade-off

A pruned body is gone from the model's view. The note names the spill path, so the bytes stay
reachable (a spill is only reachable while the conversation names its path - `ResultSpill`), and
the spill file itself is the archive of the removed body (no `CompactArchive` needed). The newest
`KEEP` previews stay verbatim, so what a live turn just read is never evicted.
