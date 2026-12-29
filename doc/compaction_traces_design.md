# Compaction traces: keeping the chain a summary replaced (issue #611)

A compaction replaces the working chain with a summary, so every message it drops
is gone from `session.json` the moment the compacted chain is saved. This feature
parks each dropped chain in its own file, tells the user where it went, and keeps
the number of files bounded. It is the compaction analogue of the tool-result
spill window (`doc/tool_output_budget_design.md`, `ResultSpill`), and shares that
shape deliberately.

Verified against `feat/611-compact-trace-archive`, based on `master` `6d7854b`.

Cross-refs: #611 (this), #551/#595 (the spill window this mirrors), #503 (the
compaction fork's retry), #548 (the dir-per-job layout the trace dir sits in).

---

## The four asks, and where each lands

1. **A dropped chain goes to a separate file, not the live session.**
   `CompactArchive#write` (lib/compact_archive.rb) writes the messages leaving the
   chain under the job's own directory, one JSON file per compaction:
   `.harness/sessions/<id>/jobs/<job>/compacts/compact-<seq>.json`. The session
   chain itself is unaffected - it still holds only the summary plus the retained
   tail - so the dropped messages are preserved for inspection without ever being
   reloaded into a live conversation.

2. **Auto and manual compaction both say where the old chain went.**
   `SessionManager#archive_compacted` emits one `:compact` note (`label: "trace"`,
   "previous chain saved to <path>") on every write. Because it is emitted inside
   `archive_compacted`, it covers every compaction path from one hook: manual
   `/compact`, the before-send auto-compact, the context-exceeded retry, the
   pending-point retry, and in-loop compaction. The path is a working-dir-relative
   path the USER can open; the model reaches the dir with the shell, not the file
   tools (`.harness/` is harness state - `doc/sensitive_paths_design.md`).

3. **The dir is bounded, so a long run cannot flood the disk.**
   `CompactArchive#prune` keeps the newest `compact.traces_keep` files (built-in
   `DEFAULT_KEEP` 10, 0 disables) and runs at the same moment as the write. Ordered
   by the `<seq>` in the name, not mtime - the only reliable order across a resume,
   because a resumed run keeps appending to the same dir. This is the same rule the
   spill window uses.

## Where it hooks in

Every compaction path already funnels through two methods, so archiving is two
call sites, not one per entry point:

- `SessionManager#compact_session` - captures `@turn_engine.session.chain.to_a[1..]`
  AFTER the summary is requested and BEFORE `Session#compact` mutates the chain
  (a conversation snapshot, including the just-written summary of any prior
  compaction), then archives it. The saved path rides back in the result hash as
  `trace_path:`.
- `SessionManager#check_inloop_compaction` - captures `chain.to_a[1..]` BEFORE
  `@turn_engine.session.chain.replace_with(new_chain)` (the whole mid-turn work
  trail), then archives it.

The archive lives on the TurnEngine as `TurnEngine#compact_archive` (memoized, per-job),
built with `keep: settings.compact_traces_keep || CompactArchive::DEFAULT_KEEP` -
exactly how `TurnEngine#result_spill` is built. The default therefore lives in the
class, not in `SystemSettings`; the config key is a nil pass-through like
`output_spill_keep`.

`archive_compacted` is best-effort and guarded: it returns nil when the harness
exposes no archive (a harness double, or a sub-agent harness) so a compaction
never depends on it, and it rescues write/prune failures to a `:warn` - a trace
that fails to save must not undo a compaction that already succeeded.

## Why not change the base session file format

The issue floated "messages in a separate file always". That was declined: the
observable outcome - the dropped chain preserved in a separate file, its location
reported, the count bounded - is fully achieved by the trace archive without
splitting `session.json`, which would have touched the resume, `/sessions`, and
search read paths for no additional user-visible benefit. The trace file is a
snapshot, not a live store: nothing reads it back, so it costs one write per
compaction and nothing else.
