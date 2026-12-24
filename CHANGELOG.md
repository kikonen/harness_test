# Changelog

GENERATED FILE - do not hand-edit it. The procedure, the condensing rule and the
horizon rule: `doc/changelog_generation.md`.

**A merged PR's body IS its changelog entry.** A PR does not touch this file any
more - no section, no entry, no "Record the #N in CHANGELOG" fix-up commit.
Regeneration is its own docs-only PR.

Issue numbers link to https://github.com/kikonen/harness_test/issues/<n>.

Horizon (measured 2026-12-24 against master `e1cb7fc`: 375 merged PRs, 311 in
the horizon (>= 2026-10-10), 64 older):

- 2026-12-24 .. 2026-10-10 (311 merged PRs): one bullet per merged PR, keyed on
  its PR number; a bullet may wrap to at most 5 lines at 80 columns.
- older than 2026-10-10: nothing here. `git log` and `gh pr list --state merged`
  are the archive; the horizon moves on each regeneration.

A subsystem's rationale is NOT here - it is in `doc/<topic>.md` or the issue.
Measured at generation: 54 design docs on master; 46
of them are pointed at from a bullet below; the rest have no bullet yet.
Doc pointers all resolve to docs on master, except four past bullets still
citing `doc/task_design.md` (renamed since; this file is append-only).

## 2026-12-24
- #830 HistoryManager's two bare puts - the last left in lib/ - are gone: under
  ACP $stdout is the protocol wire, and a history load failure printed prose
  before the first JSON-RPC reply. The class takes a required logger: and both
  rescues log ErrorText.detailed. Suite 4112/0 (2 new in
  spec/lib/history_manager_spec.rb). Issue #827.
- #828 doc-only note in doc/acp_design.md: the consent the harness asks for is
  the client's to answer - under T3 full access session/request_permission
  resolves from the client's own policy, no dialog rendered. The harness can
  guarantee a dialog reaches the client, never that it shows. Refs #756.
- #826 saves the consolidated thread-safety audit: four read-only sub-agent
  audits beyond the #615 scalars (job system, event/drain, persistence,
  peripheral threads); its four violations are filed as issues #822, #823, #824,
  #825. Doc-only, no code change.
- #820 the unguarded Job scalars are recorded as a deliberate decision, not an
  oversight: one NOTE CROSS-THREAD comment per scalar in lib/job.rb plus a short
  section in doc/task_model_design.md. Comments and doc only, no code change.
  Closes #615.
- #818 harness.restart is not registered at all under ACP: CLI#run returns at
  run_acp before the relaunch handshake, so the tool would promise a relaunch
  that never comes; SystemSettings#acp? now gates its registration. Suite
  4098/0; spec/lib/tool_registry_builder_spec.rb and
  spec/lib/system_settings_spec.rb. Closes #794.
- #817 a chain entry is a Chain::Message value object - the chain becomes a
  module (Chain::Messages plus one file per shape). from_h validates where the
  entry is built, unknown keys survive in an extras bag, readers case on the
  class, backends get plain hashes. Suite 4108/0; save -> restore -> save
  byte-identical. From issue #803.
## 2026-12-23
- #816 UI::Dialog.capability declares what the front end can show (typed answer,
  multi-pick); DialogTool and CommandRunner ask before building, so a model
  ui.dialog or a run.command consent with prefix offers degrades to a showable
  shape instead of being declined unseen and reported as a user cancel. Typed
  answer over ACP is still undelivered - issue #805 stays open. Suite 4087/0.
- #814 the periodic save writes only what changed: write_json_if_changed
  compares each payload with the bytes on disk (also repairing files deleted or
  edited behind the run's back), and only real writes log - the per-job beat
  drops to debug. Dedupe compares bytes, not strings (binread vs UTF-8 == is
  false for non-UTF-8). Section in doc/session_layers_design.md. Closes #766.
- #812 a cancelled turn no longer orphans the process tree run.command spawned:
  CommandRunner#read_child_in_group wraps the wait in a begin/ensure that kills
  the tree on any unwind, guarded by a join(0) liveness check so a reused pid
  cannot be signalled. Measured six times: every cancelled step's command ran to
  completion. Suite 4055/0; spec/lib/command_runner_spec.rb. Closes #800.
- #811 Chain freezes its array and every entry (deep: Hash/Array/String), so a
  reader that edits the conversation raises instead of corrupting it; writes
  rebuild the array so to_a stays allocation-free, and the safety check's fork
  is sliced rather than dup+pop - a frozen dup would have silently stopped it.
  Suite 4079/0. From issue #802.
- #810 the dialog frame's "[N dialog(s) waiting]" badge is painted with the
  :dialog_alert palette role through a shared paint_dialog_alert helper, so the
  queue behind the served dialog is visible at a glance; the palette is resolved
  per frame, so a /palette switch reaches it. Suite 4045/0. From issue #785.
- #809 a Chain object (lib/chain.rb) is the sole writer of the working chain:
  five named appenders funnel through one append, replace_with swaps contents in
  place, Session#messages is deleted, and the chain queries move off Session
  onto it. Saved records stay byte-identical. Suite 4054/0; 10 new in
  spec/lib/chain_spec.rb. From issue #801.
- #808 /about and /session split by scope (issue #786): run facts (model,
  endpoint, pid + kill hint, consent postures, MCP) go to /about, session facts
  (id, tag, log-file row, counts, pending /retry) to /session. Session#summary
  trades process_id: for log_file:. Suite 4044/0; routing rule in
  doc/about_session_split.md.
- #807 git_status_tool_spec's throwaway repos are built with `git init -q -b
  master`, so the "## master" header assertions no longer depend on the
  machine's init.defaultBranch (the three failures pre-existing on master go
  away). No production code touched.
- #798 an interrupted round's open tool calls are repaired:
  TurnContext#request_chain closes every call Session#unanswered_tool_calls
  names, inserting each tool result beside its own call, so the chain leaves in
  the shape a chat server accepts and the fix survives the next save. Suite
  4044/0 (10 new); doc/interrupted_round_design.md. First half of #792.
- #795 session/prompt landing mid-turn steers the live turn: routed via
  JobRegistry#route_input without the turn lock, injected at the next request
  boundary, answered at once. A cancel settles the turn immediately and holds
  the worker for CANCEL_WINDOW (2s) so the carrying note can steer. Closes #764.
## 2026-12-22
- #790 ACP session/load: advertises loadSession, restores the job and replays
  the saved chain as session/update notifications; Acp::SessionStore persists
  the sessionId -> job_id map (.harness/sessions/<run id>/acp.json, newest match
  wins). Tool input/output stay out of the replay. Specs: acp/replay_spec,
  acp/session_store_spec. Closes #768.
- #789 /reasoning gains a display posture (issue #784): `on` (default, no cap),
  `off`, or a count of wrapped lines per plan: entry, plus `status`; the cap
  lives in UI::Renderer at draw time, so console, /replay and the resume redraw
  all obey it while the stored record stays whole. Persisted in system.json.
  Suite 4003/0; doc/reasoning_display_design.md.
- #781 MainLoop's dialog state collapses from @active_dialog + @deferred_dialogs
  into one priority list (head is always presented; every head change goes
  through present_head), and /dialog walks the queue - `next`/`prev` rotate it
  and a walked-past dialog keeps its draft. Suite 3925/0; pinned in
  spec/lib/main_loop_spec.rb; doc/dialog_design.md. Closes #778.
- #780 /replay accepts a trailing count (`/replay job 1 20` went from 10 of 12
  shown to 12 of 12 in a 12-line registry; the count is the first bare number
  that is not the selector's own argument, on either side), and the /jobs table
  points at it - user-facing only, agent.list stays clean. Suite 3926/0; the
  rule is recorded in doc/session_layers_design.md. Closes #752.
- #779 jobs.await blocks the turn until one job - or the first / every job of a
  set (`all:`) - delivers or the deadline passes (default 120s, cap 300s); a
  claim consumes the delivery so nothing is read twice, and a job gone from the
  run is named, not waited for. Suite 3967/0;
  spec/lib/tools/jobs_await_tool_spec.rb; doc/await_tool_design.md. Closes #773.
- #777 tool-facing texts say "requires explicit user approval", not grant
  mechanics (six tools incl. file.delete, dir.delete, memory.delete);
  session.note's grant-recording convention and the harness.md access-modes
  bullet are dropped - the model cannot grant anything. Suite 3891/0; pinned in
  spec/lib/tools/dir_delete_tool_spec.rb. Closes #759.
- #771 a waiting dialog gets a loud spinner segment (own glyph, cadence, palette
  role, survival priority) keyed on outstanding DIALOGS via
  Job#awaiting_dialog?, not any awaiting job; one dialog on screen at a time,
  /dialog reaches the held queue. Suite 3922/0; spec/lib/ui/spinner_spec.rb,
  spec/lib/main_loop_spec.rb. Closes #753.
- #770 the instruction a sub-agent was started with rides on the job as
  Job#mission, persisted in job.json: /jobs and /jobs history gain a mission
  column (trimmed jobs read it off the HistoryEntry) and agent.list a mission=
  cell, so a compacted parent can re-query its tasks. Suite 3882/0;
  spec/lib/jobs_command_spec.rb, spec/lib/agent_list_tool_spec.rb. Closes #749.
- #769 native time.sleep tool: blocks the worker capped at 300s (over-cap
  clamped), abort-interruptible, no shell or consent; time.* is now granted to
  sub_agent and tools.list / tools.search report the manifest-admitted set, not
  the pre-filter registry. Suite 3879/0; contract in
  spec/lib/tools/sleep_tool_spec.rb and doc/sleep_tool_design.md. Closes #750.
## 2026-12-21
- #758 ACP (Agent Client Protocol v1) over stdio: NDJSON JSON-RPC transport with
  per-request threads, v1 method surface, session/update stream, client MCP
  servers, model selection via config options, consent answered by the client
  via session/request_permission, --acp flag. 119 ACP specs plus 3 in
  spec/lib/tool_call_runner_spec.rb; design in doc/acp_design.md. Closes #756.
- #757 fix bin/wt-*: wt-add, wt-list, wt-remove, wt-update were committed mode
  644 and failed with "Permission denied" (wt-common stays 644, sourced not
  executed); bin/wt-add now surfaces gh's real stderr and, when the number is an
  issue rather than a PR, says so and points at `bin/wt-add <branch-name>`.
- #754 `Job#retryable?` is now the one predicate behind the `[retry?]` hint
  (live job, harness present, chain ends unanswered); MainLoop.retry_badge, the
  /jobs status cell and RetryCommand#retryable_jobs all read it. Suite 3743/0;
  spec/lib/job_spec.rb, spec/lib/main_loop_spec.rb. Closes #751.
## 2026-12-20
- #747 The live /jobs roster gains a `now` column (issue #746): each job's
  latest `:spinner_detail` head, clipped at 36 chars, "-" until the job emits
  one; `Dialog#show` points the status head at the ask before blocking.
  Mid-tool-loop the head stays the round announcement. Specs: dialog_spec,
  jobs_command_spec. Suite 3736/0.
## 2026-12-19
- #745 `file_cache` is a required positional in file.read, file.write,
  file.patch, file.touch and git.patch: the `= nil` defaults existed only so a
  spec could build a tool without it; ToolRegistryBuilder always injects a
  SessionFileCache. Truthy guards dropped; each tool spec gets a real fresh
  cache. Suite 3724/0.
- #744 `/retry` re-sends every job's pending chain, not just the foreground's
  (issue #742): each retryable job (!finished? && !running? with a pending
  session) gets its round via a `:retry` QueuedEvent on its own worker queue;
  mid-round jobs are skipped on purpose. `/jobs` marks them `pending (retry)`.
  Specs: retry_command_spec, jobs_command_spec. Suite 3729/0.
- #743 Worker stop lets the loop read the `:shutdown` it posted (issue #719):
  `wait_for_turn_end` takes an absolute deadline so `stop` joins; StopSignal is
  raised only for a live round - raised into an idle thread it escaped via
  Thread#join (19 in 2000 stops). `EventQueue#release_worker_claim` returns the
  staged window when a thread dies. Specs: worker_spec, event_queue_spec.
- #741 The dialog is a mode of the main loop (issue #740):
  `service_active_dialog` reads through the run's ONE `InputPath#read`, retiring
  Dialog#perform_choice_read. A bare line answers; `/command` or `!cmd`
  dispatches and the dialog stays open; Ctrl+D/EOF cancels. `/dialog` re-prints
  the ask. doc/dialog_design.md. Specs: main_loop_spec, dialog_command_spec.
- #739 A test run leaves the box some CPU (issue #738): bin/rspec computes the
  worker count itself - half the cores, floored at 1 - and passes `-n`;
  PARALLEL_TEST_PROCESSORS still wins when set. Measured on 8 cores: before, 21
  ruby.exe processes; after, 4 workers, 3711/0 in 88s under load.
  doc/dev_environment.md. Suite 3711/0.
- #737 The restart handoff rides argv, not the environment (issue #727):
  bin/harness passes a handoff file via `--relaunch-file`, so nested run.command
  children can no longer inherit HARNESS_RESTARTED. The reader CONSUMES the file
  so a stale relaunch cannot resume it. cli_spec pins the flag. Suite 3686/0.
- #736 Sub-agents inherit the run's MCP tools via a new reserved manifest
  pattern `mcp:*` (`ToolManifest::MCP_TOKEN`). `ToolManifest.names_for` resolves
  the token against the connected servers' tool names (without mcp_names it
  admits nothing; `!mcp:*` negates it), so a sub-agent registers from the shared
  manager's stored tools/list answer. doc/mcp_design.md. Suite 3711/0.
- #735 `agent.spawn(write: true)` launches a writer (issue #731): the writer is
  a manifest row (`sub_agent_writer: full`); a manifest admitting file.write is
  built on the REQUESTER's FileList, else the peer hits a consent dialog a
  background job can never answer (issue #609). Gotcha: `write:` is read
  strictly as boolean. doc/task_model_design.md. Suite 3701/0.
- #733 The sessions listing summarizes its jobs column instead of listing rows
  (issue #726): a bare count when every job finished, plus "(N unfinished)" for
  pending/running/interrupted ones. `SessionLocator#job_breakdown` carries the
  saved status; save/resume/search untouched. Specs: sessions_command_spec,
  session_locator_spec. Suite 3682/0.
- #732 One `Mcp::Manager` per run, built by HarnessFactory and shared by every
  job Harness: a declared MCP server connects ONCE per run instead of once per
  job; `Manager#load` is idempotent and a failed server stays failed. Harness
  and ToolRegistryBuilder take a required `mcp:` kwarg; the CLI closes the
  manager once at shutdown. doc/mcp_design.md. Suite 3684/0.
## 2026-12-18
- #729 The 60 s save heartbeat writes the system half too (issue #725):
  `SystemSaver#save_system_half` writes system.json + every job's json. Only the
  exit save wrote system.json, so a chain dir missing from the jobs[] index was
  unrebuildable and the next run's prune deleted it. `Session#to_h` gains
  `chain: false`. Specs: main_loop_spec, system_saver_spec. Suite 3678/0.
- #728 `agent.explore`'s status line no longer claims the peer runs "its own
  tool loop" - the loop deleted by the shared-engine rework. It now reads
  "(read-only sub-agent, its own job)", keeping the two facts the caller needs:
  read-only, and findings arrive later as a message. Wording only; no spec
  pinned the old phrase.
- #721 The sub-agent round drives the shared turn engine instead of a private
  loop: tool loop, compaction, stats and dialog protocol run through `run_prompt
  -> TurnRunner`, so its log lines and auto-compact match the foreground.
  Streaming follows the JOB: `Harness#stream?` is settings.stream? AND the job
  is the foreground. doc/task_model_design.md. Suite 3648/0.
## 2026-12-17
- #724 The freeze-dump example waited on `File.exist?(LOG_FILE)` while
  `File.write` creates the path a moment before filling it, so a loaded runner
  read an empty log (the one red example on the #720 commit; issue #723).
  `settled_dump_log` now polls until two consecutive non-empty reads agree.
  lib/freeze_watchdog.rb untouched. Suite 3663/0.
- #722 A job's message chain lives in its own `jobs/<id>/messages.json`, not in
  `session.json` (issue #650; ~82% of the file's bytes). The writer writes the
  chain FIRST so an interrupted save stays recoverable. Non-destructive: no
  migration, both layouts resume. Suite 3652/0.
- #720 Config gains `sub_agents.params`: per-type LLM parameter overrides
  alongside `sub_agents.models`. Unknown type or param keys raise; params go
  through the job's `SessionManager#param_overrides` after the profile step, so
  they win over whatever `models` resolved and survive the peer's `/model`
  switches. doc/task_model_design.md. Suite 3663/0.
- #718 Control signals stay staged for `Worker#dispatch`, the one place that
  applies their rule (issue #716): the sweep's claim grabbed `:stop`/`:shutdown`
  and crashed or ran cancelled work as a turn. `peek_processable` gained a
  `control:` policy; a StopSignal that misses its round is absorbed rather than
  killing the worker. Specs: event_queue_spec, worker_spec.
- #717 The run survives a lost stdin handle (reline EBADF family): both Reline
  read paths in UI::Editor run through `with_stdin_recovery`, re-attaching stdin
  via CON on Windows and retrying once on SystemCallError; failure answers
  `:eof` - the idle prompt quits with a session save, a live-turn read aborts
  only the turn. Suite 3635/0.
- #715 Two status-line fixes. Issue #624: the spinner context reads the new
  `Session#context_current` (measured anchor + growth estimate) instead of the
  last request's size, which lagged by every tool result; compaction trigger
  logic untouched. Issue #591: the step line carries the capped iteration (`iter
  7/200`); `emit_step` gains iteration:/max_iteration: keywords. Suite 3631/0.
## 2026-12-16
- #712 Investigation of the random MSYS2 terminal input freeze (issue #699):
  findings only, no fix. analysis/699/findings.md traces the upstream bug family
  (rubyinstaller2#288 -> reline#827, fixed by reline#875 for Reline::Windows
  only, never selected under an MSYS pty). New opt-in lib/freeze_watchdog.rb
  dumps thread backtraces on a trigger file. Suite 3612/0.
- #711 Dialog heads name the asking job when a parent ui.dialog and a sub-agent
  escalation are both on screen: the drain loop stamps `UI::Dialog#source` and
  `head_label` appends it (`[dialog - job 2 sub_agent]`), composing with the
  `[dialog i/N]` group label. Presentation only; routing and reply-channel logic
  untouched. Specs: dialog_spec, main_loop_spec. Suite 3613/0.
- #704 A dialog no longer blocks the drain loop (issue #639): MainLoop keeps
  `@active_dialog` and collects the answer across ticks via a peek-gated stdin
  read while other jobs' events drain freely. Non-peek hosts (Windows, test
  doubles) read immediately; a second dialog is deferred; free-text details
  still block. Suite 3598/0.
## 2026-12-15
- #709 Spec-only pin for the launcher's first-run arg pass-through (issue #695):
  asserts bin/harness contains `run_args=(--verbose "$@")` so the regression
  that silently dropped --resume/--continue/-m/--list-sessions on the FIRST
  invocation cannot return. Fails on the pre-fix launcher (8538624), passes
  against the fix. Suite 3609/0.
- #708 Fix the #695 regression: the relaunch loop initialized
  `run_args=(--verbose)` and never folded in the caller's args, so the first
  invocation dropped every flag (--resume, --list-sessions, --delete-session,
  -m, --continue). Fixed with `run_args=(--verbose "$@")`; a RELAUNCH still
  re-enters with `--resume <id>` only, intentionally (per #502).
- #707 Verbose logs no longer dump the whole system prompt on every `run_prompt`
  (issue #705). The new `Harness#system_prompt_manifest`, computed in
  `build_system_prompt` so it never re-reads files, logs one manifest line
  (total/base/harness.md sizes + workdir); a head+tail snip was rejected because
  it hid the workdir line. Specs: harness_system_prompt_spec. Suite 3599/0.
- #706 Grouped `ui.dialog` calls get heads labelled `[dialog 2/3]` (part of
  issue #658): TurnRunner opens a group of size N on the Worker, each DialogTool
  claims its slot via `Worker.current.next_dialog_position`. A group under two
  is never labelled, so a standalone dialog renders byte-identical. Specs:
  dialog_spec, worker_spec; doc/dialog_design.md. Suite 3606/0.
- #703 Workdir reads route through `SessionLocator` (issue #627), which now
  `expand_path`s the workdir at init so every consumer reads one canonical form
  (FileList expanded, the locator did not). History manager, resume CLI, /about
  and FS stores read `@locator.workdir`; file/git tools, CommandRunner,
  web.fetch keep `file_list` for permission logic. Suite 3588/0.
- #702 A peer relay turn is framed once (issue #612):
  SessionManager#run_peer_messages no longer splices RELAY_INSTRUCTION into
  every held peer entry - each message keeps its own faithful user entry and a
  single framing entry trails them, scoping itself by the PEER_MESSAGE_PREFIX
  headers and a count.
- #701 Output budget: one notice, and the limit holds including it (issue #606):
  clamp_bytes no longer embeds a notice; NOTICE_RESERVE (320) comes off the
  limit via content_limit, so a clamped result stays inside output_result_bytes;
  a cap that cannot shrink the text returns it whole. Specs: output_budget_spec.
  Suite 3596/0.
- #697 harness.restart tool plus a launcher relaunch loop (issue #695): the tool
  records a request with an optional note on SystemSettings, gated by config
  restart_tool: true (default off); the run ends and CLI returns exit status 75;
  bin/harness loops on exactly 75 and re-enters --resume. A 75 with no
  handed-over id aborts rather than resuming a stranger session. Suite 3580/0.
## 2026-12-14
- #700 Worker#service_block_events performs one chain write per sweep (issue
  #673): all :save asks drain, then perform_save runs once after the block
  events. Master coalesced identical queued asks only by Struct equality, and a
  :save in the same sweep as :compact wrote the pre-compact chain. Repro:
  analysis/673/measure.rb; specs in spec/lib/worker_spec.rb. Suite 3568/0.
- #693 PR workflow rules added to harness.md (issue #692): rebase the branch
  onto origin/master in the worktree and re-run the full suite before merge - a
  rebase-merge proves only textual applicability, so interacting changes can
  land broken - and fast-forward master after merge. First real catch: the #614
  spinner pin vs the #680 +N marker broke master. Suite 3555/0.
- #691 The spinner row-ownership pin no longer asserts the literal frame text
  "Sending... [job 0 main]" - issue #680 moved the live-peer count inside the
  job tag, so the frame is matched by pattern. The pin still catches the
  original bug (frame text surviving in front of the status line). Suite 3555/0.
- #690 CLI rescue error lines route through renderer roles (issue #469): the
  prompt rescue and abort_turn "[interrupted]" lines become the :ack role, the
  turn-failure line moves from unpainted :kind to the painted :error role, and
  the idle asides become wrapping :note lines. Specs: command_handler_spec,
  cli_spec, main_loop_spec. Suite 3560/0.
- #689 Job#finish saves the chain exactly once (issue #674), closing the
  auto-save-OFF gap of issue #672: save_finished_chain routes like
  SystemSaver#save_run - a running round posts one :save on the worker queue, a
  parked or missing worker means the drain thread writes itself. Only the job's
  chain file is written. Specs: job_spec, job_registry_spec. Suite 3566/0.
- #688 Status lines never share the spinner row (issue #614): the drain loop
  erased the frame per batch keyed to its FIRST event, so a batch starting with
  :spinner_detail printed tool status onto the frame's row. Now
  MainLoop#print_line erases the status line before ui.puts;
  doc/worker_design.md corrected. Suite 3550/0.
- #685 The spinner badge shows how many other live agents the run has (issue
  #680): a `+N` marker inside the job tag (`[job 0 main +2]`) counts registry
  jobs that are not the shown one and not finished; absent at zero.
  MainLoop#active_agent_count re-reads per frame; the /replay header stays
  without it. +5 specs; suite 3552/0.
- #684 Batch 1 of the cleanup for issue #682: file.delete, file.rename, and
  dir.delete take file_cache as a required collaborator (ToolRegistryBuilder
  always injects a real SessionFileCache), and CommandRunner's @settings guard
  goes; the nil-guard specs existed only so unit specs could skip the cache, and
  the two pure nil-path specs are removed. Behavior-preserving; suite 3517/0.
- #683 The idle line shows a `[retry?]` badge when /retry is possible (issue
  #671): MainLoop#modeline_text gates it on Session#pending?, the exact
  predicate /retry itself uses, so hint and command can never disagree. Idle
  line only - a running turn is never waiting on a retry. 5 new specs in
  spec/lib/main_loop_spec.rb.
- #681 Config-driven sub-agent round limits and an enable switch (issue #622):
  sub_agents.limits maps the explore/spawn/default kinds to max_iterations and
  max_findings (built-in defaults 12 / 2000), and sub_agents.enabled false makes
  HarnessFactory force may_spawn off for every job so agent.* is never offered.
  Config-only, documented in config.example.yml. Suite 3518/0.
- #679 Sub-agents get an identity and one chain (issue #677): HarnessFactory
  builds a sub_agent_role_note (job id, requester, no ui.notify, nesting budget)
  and SubAgent#round runs over the job's own session chain, so a conversable
  peer's follow-up sees what round 1 answered. Specs: sub_agent_spec,
  harness_factory_spec. Suite 3501/0.
- #678 Sub-agent tool results pass through the output budget + spill (issue
  #619): SubAgent#tool_result bypassed ToolCallRunner#budget_result, leaving a
  sub-agent's oversized results unbounded. New seam
  ToolCallRunner#budget_tool_result; the sub-agent routes through it and spills
  into its own job dir. Suite 3499/0.
- #676 Per-session tags (issue #670): /tag shows, sets, or clears a short unique
  label (unique per working directory); it shows beside the id in /sessions and
  /about, and --resume <tag> / --delete-session <tag> resolve it. Persisted in
  system.json; /tag does not force a mid-turn save, the next prompt boundary or
  exit persists it. Specs: tag_command_spec, session_locator_spec. Suite 3509/0.
- #675 Sub-agent usage is recorded into its own session (issue #657):
  SubAgent#round bypassed TurnRunner, so /jobs and agent.list showed a blank
  ctx. Each chat response is recorded via session.record_stats; the LAST call
  wins (it carries the whole chain, no summing), the session stays empty? so
  save/resume is unchanged. sub_agent_spec. Suite 3494/0.
## 2026-12-13
- #672 Save heartbeat skips finished jobs (issue #665): a finished one-off with
  a parked-but-alive worker was re-saved every 60s forever; its chain is static
  and the exit save writes every job anyway. With auto-save OFF the heartbeat
  was the only mid-run writer, so a hard kill can now drop a short finished job.
  Contract: spec/lib/main_loop_spec.rb
- #668 The REQ: log line now carries the scalar request parameters (issue #669):
  BaseBackend#build_request takes the prebuilt body and a request_params(body)
  helper renders model/sampling/reasoning effort (no chain, tools, or nested
  values). Unset params are absent, so the line proves an override applied.
  Contract: spec/lib/base_backend_spec.rb.
- #667 Worktrees rules (harness.md) gain one bullet: the session's declared
  working_dir can be the main checkout while the branch lives in
  .worktrees/<slug>, so file tools, bare git.*, and bare bin/rspec resolve
  against master. Rule: root the session at the worktree, or prefix every path
  and cd / git -C for every call. Docs only.
- #666 One dispatcher for idle and live submits (issue #661): new
  CommandHandler#dispatch reads InputKind once and returns :text for bare lines,
  which the caller owns. run_mid_turn is deleted. Invariants kept: bare text
  never routes through the handler and the loop stays the sole console writer.
  Specs: command_handler_spec, main_loop_spec. Suite 3484/0.
- #664 The working directory is stated once in the system message instead of
  wrapped around every user turn (issue #601): Harness#build_system_prompt
  appends it (survives compaction, rebuilt on rules re-read and resume) and
  build_user_prompt returns only the trimmed instruction. The planning-mode
  advisory stays per-turn since it toggles mid-run. Suite 3487/0.
- #663 Sub-agent tool availability now comes from the manifest (issue #636): the
  sub_agent manifest declares `agent.*`, the AGENT_LAUNCHER_TOOLS constant is
  deleted, and the allow-set is exactly ToolManifest.names_for(kind, registry).
  Launcher registration stays gated on may_spawn depth: an at-cap job registers
  no launchers. Specs: tool_manifest_spec, harness_factory_spec. Suite 3484/0.
- #662 Tool availability is declared by pattern in config/tool_manifests.yml and
  MCP connect is gated per kind (issue #652): entries are `full` or patterns; a
  tool passes iff it matches one positive and no negation. The read-only
  sub_agent grants no MCP namespace and connects nothing, cutting a resume with
  N sub-agents from N+1 MCP handshakes to 1. Suite 3483/0; doc/mcp_design.md.
- #660 A live `!` bang command runs on the main thread instead of being
  mis-routed to the model as a note (issue #647). New InputKind.of classifies
  "!" / "/" / text, and both CommandHandler#handle and
  MainLoop#read_pending_note? switch on it, so the two read paths agree. A live
  bang never touches the model or event queue. Suite 3455/0.
- #659 Sub-agents route to a model profile per launch kind (issue #630): new
  sub_agents: config block - models per explore/spawn/default kind, plus
  max_depth. An unknown type key is a load error; an unknown profile id warns
  and falls back at build. The profile is applied through the job's
  SessionManager#apply_profile; main is never routed. Suite 3463/0.
- #656 agent.list now carries each peer's model, reasoning, and context, fixing
  issue #617.
- #655 Sub-agents can spawn peers of their own under a nesting depth cap (issues
  #631, #520): agent.* launchers are offered to depth-capable sub-agents, with
  the new depth cap config.
- #654 Soften a known GUI launcher's non-zero empty exit on the interactive bang
  path to a neutral warn (issue #648): explorer/start/open/xdg-open/cygstart
  exit non-zero on success, which read as a failure plus a misleading "nothing
  to inspect". The exit code stays authoritative in the result string and log;
  the run.command tool path is unchanged.
- #653 OutputBudget.fit returns an already-fitting result byte-for-byte, no
  false truncation (issue #651): split("\n") drops the trailing empty field, so
  any result ending in a newline came back one byte short and every normal
  result spilled with a bogus "N bytes omitted" notice. fit now short-circuits
  text inside all gates; regression spec in spec/lib/output_budget_spec.rb.
- #649 wt-list gains a per-worktree status brief (closes #645): clean / N
  modified / N untracked, ahead/behind vs upstream, and --pr adds the branch's
  gh PR state (best-effort, omitted without gh). Scoping by id (path, branch, PR
  number, dir basename) or glob ('feat/*'); --porcelain output unchanged.
- #646 Park each dropped chain in a per-job compaction trace file (issue #611):
  every compaction path writes the leaving messages to
  compacts/compact-<seq>.json under the job dir, pruned to compact.traces_keep
  (default 10, 0 disables). A failed write never fails a compaction.
  doc/compaction_traces_design.md.
- #644 harness.md: clarify the worktree lifecycle - wt-add <branch> STARTS a new
  PR (checked out into .worktrees/<slug>, never by switching the main checkout),
  wt-add <PR-number> inspects/tests an existing PR; keep a worktree until its PR
  is merged, wt-remove belongs to post-merge cleanup. Docs only.
- #643 /about and /session show the session id; /about's compact scalar facts
  render as a field | value table (issue #613, half): Session#summary takes a
  caller-supplied session_id: (Session carries no id itself). Long explanatory
  lines stay prose - a whole sentence wraps badly in a narrow cell.
  Content-based assertions in about_command_spec; suite 3413/0.
- #642 about_command spec asserts content, not console line-wrap: /about emits
  that line as :note prose that UI::Renderer word-wraps, so a
  contiguous-substring assertion broke in any deep working directory (a
  .worktrees/ checkout surfaced it). The spec's run helper normalizes
  whitespace; no product change.
- #641 bin/wt-* git worktree helpers so several PR branches sit on disk at once:
  wt-common sourced lib, wt-add <PR|branch> (creates a missing branch off
  origin's default, derives .worktrees/pr-<N> or .worktrees/<slug>, seeds
  gitignored setup, bundle check/install), wt-remove (refuses main checkout),
  wt-list, wt-update. harness.md documents the workflow.
- #640 Interrupt force-stops a turn that ignores StopSignal (issue #604):
  MainLoop#abort_turn escalates to Job#stop_worker (Worker#stop, last resort
  thread.kill) when the cooperative abort left turn_live - else a round blocked
  in a C call stayed alive and the next submit became a steering note into the
  abandoned turn. Test in main_loop_spec.
- #638 Keep the foreground job (main #0) in the live roster after its own turn's
  :done: JobRegistry#record no longer finishes a foreground target on :done -
  :done ends its TURN, not the JOB; stale :running is repaired back to :pending
  by the idle worker tick. Pinned in worker_spec, job_registry_spec,
  jobs_command_spec; doc/task_model_design.md.
- #637 Surface a sub-agent's ui.dialog to the user (closes #633): a background
  job's dialog is escalated on the main thread instead of auto-cancelled; while
  a turn is live the ask is held (@deferred_dialogs) and served on the first
  idle tick. The loop replays that sub-agent's own buffer tail for context;
  status lines carry an "N want input" flag. doc/dialog_design.md.
- #635 Fix: foreground turn-end no longer cascade-closes agent.spawn peers -
  Job#finish skips close_open_children for the foreground job, whose :done ends
  a turn, not the job. The main job's nil launch fell back to closes_on_done?,
  closing its conversable peers at turn-end; real teardowns still cascade.
  Regression spec in spec/lib/job_registry_spec.rb.
- #632 Agent lifecycle safety (issues #608/#520): Job#finish, JobRegistry#retain
  and remove_job cascade-close a job's still-open descendants, so no orphaned
  peers; spawn_job enforces DEFAULT_MAX_SPAWN_DEPTH (NestingLimitError rescued
  into a tool answer) and /jobs shows a depth column. The main job (#0) is never
  finished while the session is live. Suite 3403/0.
- #629 agent.list and /jobs separate live peers from finished ones (issue #618):
  a finished job trimmed past tasks_kept now leaves a lightweight, bounded,
  run-only HistoryEntry (model/reasoning/context captured at trim time) instead
  of vanishing silently; /jobs history lists them. agent.list splits messageable
  open peers from closed/finished and names trimmed peers from history.
## 2026-12-12
- #628 Sub-agent findings fixes: the count is tool-result MESSAGES, not
  characters (issue #620 - a real run reported "partial findings from 80055 tool
  result(s)", 80k chars), and truncation keeps head+tail per the #537 rule
  instead of head-only, reusing OutputBudget::HEAD_RATIO (issue #621). Pinned in
  spec/lib/sub_agent_spec.rb.
- #625 Resolve id+logger before the run FileList (issue #623): CLI#initialize
  built the FileList before @logger existed, so the first access grant of any
  file/dir tool raised "undefined method 'info' for nil". #setup no longer
  re-resolves; --list-sessions/--delete-session return early, minting no run id.
  Regression spec asserts cli.file_list.logger is non-nil.
- #610 agent.explore returns a handle at once; findings arrive as a peer message
  (issue #286 step A): new lib/sub_agent.rb (read-only, 12 iterations, 2000-char
  cap) and the agent_explore_tool. Job#deliver routes the :done result into the
  requester's inbox; peers cannot nest peers. specs: sub_agent_spec,
  agent_explore_tool_spec. doc/task_model_design.md. Suite 3296/0.
## 2026-12-03
- #603 One run-level MainLoop (issue #286): the drain loop owns the one registry
  queue; a turn is a WORK item on a worker parked on its OWN queue, so a
  steering note is never mistaken for work. Ctrl+C aborts a live turn, quits at
  the idle read; mid-turn /compact is a RequestEvent. A worker belongs to its
  job, never the loop. doc/unified_loop_design.md. Suite 3254/0.
## 2026-11-24
- #599 Tool manifests in config/tool_manifests.yml (issue #286): one entry per
  job kind - main/command/timed get full, sub_agent a read-only list (no
  run.command, no writes, no web.fetch). A manifest is a name list, never a
  second registry: ToolRegistryBuilder builds every instance once. Unknown kind,
  tool name or malformed YAML error at startup.
## 2026-11-23
- #598 Bound each job's results/ spill dir (issue #595): new ResultSpill#prune
  keeps the newest output_spill_keep files (default 50, 0 disables) and runs
  only from SessionManager#prune_spills at the end of both compact paths, never
  on a write. A pruned read answers "no longer kept", not "access denied".
  Specs: result_spill_spec, spill_reader_spec.
- #596 Measure the unbounded job spill dir (issue #595), analysis only:
  analysis/595/measure.sh reports per-job spill count, bytes and producing tool;
  the project's own session measured 1267 files / 7.07 MB with 1151 from
  run.command. Append-only writes and compaction dropping the preview leave
  unreachable duplicates; the fix decision stays open in the issue.
- #594 File the run log at .harness/logs/<id>-harness.log, outside the session
  dir (issue #555): a no-work run no longer leaves a phantom session dir
  invisible to /sessions and --resume, so the session-dir count equals the
  session count. Eager writes survive hard crashes that never reach exit
  cleanup. Repro: analysis/empty-session-dir/repro.rb.
- #593 Retry a compact summary with oldest entries dropped (issue #503):
  lib/compactor.rb, forked from SessionManager; Compactor#summarize drops the
  oldest DROP_ROUND (10) entries per round until accepted; non-context failures
  re-raise. The first attempt is the chain as-is, so the common case stays
  cache-friendly; contract: compactor_spec, doc/compaction_cache_design.md.
- #592 Show the process id in the startup banner and /session (issue #527):
  Session#summary(process_id:) only displays a caller-supplied value;
  SessionCommand supplies Process.pid and the platform kill hint (taskkill /T /F
  on Windows, kill on POSIX), matching the split CommandRunner#kill_process_tree
  uses. Pinned in session_command_spec, session_spec, startup_banner_spec.
- #590 Narrow git.apply to git.patch, git-produced diffs only (issue #547):
  description and the failure message redirect edits to file.patch (it locates
  hunks by context search and is atomic: FileText.write runs only after every
  hunk succeeds). New example in spec/lib/tools/git_patch_tool_spec.rb pins the
  steering wording. Suite 3169/0.
- #589 Context percentage in the step indicator (issue #586): step_context reads
  session.context_used against the model config's own window, so a mid-job model
  switch cannot misread a step; emit_step logs "step N ctx M%" so when context
  was burned is answerable after the run; UI::Renderer#boundary_line fuses only
  the percentage into the rule. doc/output_rendering_design.md.
- #584 Extract the tool loop into TurnRunner (issue #582): lib/harness.rb 1162
  -> 475 lines, call_llm ~220 -> 3 lines. A turn is one TurnRunner holding the
  loop state, handed a TurnContext of collaborators and never naming Harness;
  SessionLocator now owns session_id. Contract: turn_runner_spec,
  tool_call_runner_spec; doc/text_tool_call_design.md.
- #583 regenerated CHANGELOG.md through PR #581 (issue #305): docs-only regen of
  the generated file; dataset 263 merged PRs / 199 in horizon.
- #579 fixed steps repeated / jumping backwards (issue #577): the `step N`
  label was the per-`call_llm` loop counter, reset on every turn restart, so a
  continuous console saw 11,11,12,12. It is now a Harness-level monotonic
  `@step_number`; same PR: a tool-call count in the label (`step 8 [2]`) and a
  guard so in-loop compaction cannot fire on consecutive iterations.
- #576 renamed the `ui.note` tool to `session.note` (issue #550): the note is
  model-side state, never a UI message; the `ui.` namespace made notes read like
  user steering. `record_note` matcher, system prompt, README and docs updated.
- #581 split `spec/lib/harness_spec.rb` (3370 lines) into ten scoped files plus
  `harness_spec_support.rb` under `spec/lib/harness/` (issue #580). No test
  changed: 224 examples before and after, whole suite 3164 / 0.
- #578 drew the resume replay BEFORE the startup banner (issue #553): the saved
  tail was printed partway through the banner, so the run's facts wrapped around
  the replay. New `resume.replay_on_startup` gate (default on);
  `print_startup_banner` refactored.
## 2026-11-22
- #549 recorded the #548 design: session persistence as a harness session
  (per-agent conversation) vs a run (system) session (the JobRegistry record,
  postures, the run -> agent-session map). Design:
  `doc/session_layers_design.md` .
- #554 continued #548: `/jobs add` builds a real second agent through the run's
  `HarnessFactory`; `/replay` shows the recorded tail; a resume rebuilds EVERY
  saved job (the old `finished?` gate left background chains unwritten); a job
  carries only its own record - record before the foreground switch, seed every
  restored job from its own tail.
- #575 added `file.touch` (issue #552): the external-change reconciliation tool
  the write/patch errors already promised - re-baselines the cached digest,
  never creates or modifies the file, never bypasses a grant.
- #566 fixed the renderer width falling back to 80 columns (issue #561):
  `#width` asked only the sink, so `RULE_FALLBACK_WIDTH` became the width and
  the 80% rule was never taken. Specs pin SPEC_TERMINAL_COLUMNS=176 so a
  wrapped spec cannot pass locally and fail in CI.
- #565 fixed the steering note ack and body being two lines at different widths
  (#561): new `:ack_note` role - ack + body as ONE block at the note width.
- #563 excluded `analysis/**` from rubocop: CI was red on every run - 26 of 329
  files' offenses were in `analysis/551/measure.rb`; a repro script's style is
  not what its issue is about.
- #562 printed the resume line the user can actually run (issue #502):
  `bin/harness` is the entry point (.env, BUNDLE_GEMFILE); `-m` can contradict
  the session's saved `active_model`. Five sites fixed, not the three named.
- #569 closed #551 by measurement: the byte-budget fix (OutputBudget + spill,
  `doc/tool_output_budget_design.md`) already caps every shape the issue names
  (a 4 MB single line lands at 20,042 B); the issue's figures are a historical
  baseline.
- #571 gave a model profile three distinct facts (issues #556, #572): id (the
  selector, unique), name (display), and a required `model:` field the backends
  send on the wire - only the profile knows which model its endpoint answers
  for. Pre-id configs and pre-`model:` sessions still resume. Design:
  `doc/model_identity_design.md` .
- #573 added `/jobs delete <id>` (issue #558) and prune-at-save (issue #557):
  `JobRegistry#remove_job` + `SystemSaver#remove_job` (unlink the `system.json`
  entry first, then the job dir); `Job#interrupt` answers only a truly-awaiting
  job; the foreground job is refused.
- #564 fixed the invisible mid-turn prompt (issue #561): `poll_for_note` reuses
  the run's shared InputPath, whose `PROMPT = "  "` is a continuation marker -
  no modeline above a mid-turn read made it look like a frozen turn.
- #570 reported the stats line of a turn that aborted (issue #567): `call_llm`
  publishes the turn's measurements as state; an aborted turn prints answered-
  over-sent iterations, no `📊`/`⚡` (those describe requests that returned).
- #574 briefened comments across lib/ (issue #558): code byte-identical, long
  class headers moved to doc/ (3-line max), method comments trimmed to the house
  budget, issue refs dropped from method bodies. Suite 3132 / 0.
- #559 made the sandbox starter a repo config file (#340):
  `config/sandbox_gemfile.example.rb` is the single source `ensure_starter!`
  copies verbatim; the default gem list gained `fiddle` + `reline` (measured:
  reline is no longer a default gem and its Windows IO gate needs fiddle).
- #560 fixed the sandbox template header (#340): the seed copies the file
  VERBATIM, so text written from the template's own point of view contradicts
  itself inside the copy; rewritten true in both roles.
## 2026-11-20
- #546 moved the postures and consent flags out of the options carrier (PR1
  slice A of the #286 god-object refactor): `Harness#initialize` no longer seeds
  yolo/stream/markdown/plan/palette/safety-approve from `options`; the creator
  (`CLI#apply_initial_postures`) sets them. The four session-persisted postures
  still restore over it (#221). Design: `doc/system_settings_design.md` .
## 2026-11-15
- #530 settled the registry shape (#286 phase 0): one buffer per JOB, so the
  head key stays origin + type and the job is supplied by WHICH buffer is read
  (measured: one shared buffer collapses two live tasks into ONE cell).
- #531 landed #286 increment 1: `Job` (graph node: id, kind, status, deps, own
  buffer, own inbox, NO outbox - events go to the registry's ONE fan-in queue
  tagged with the job id, which keeps cross-job order defined) and `Registry`
  (the single poller; each event lands in the event's own job buffer). The
  main turn is job #0. Design: `doc/task_design.md` .
- #534 landed #286 increment 2: `TaskRunner#run_on_task` AWAITs a job; a task
  built for a job (its inbox IS the job inbox, its buffer IS the job buffer,
  poll reads the ONE registry queue); a background dialog denial returns
  `Job::DENIED_ANSWER` (grant dialogs excepted); `lib/input_path.rb` makes
  prompt and mid-turn note ONE read with edit state in the poll loop.
- #536 fixed an interrupted turn answering what it owes (refs #473, #424): a
  force-stopped turn answers every open request with `Job::INTERRUPTED_ANSWER`
  (STOP is not an answer, so `request()` raised); `Job#respond` is the single
  answer primitive; the raw-stdin hold is gated to POSIX hosts.
- #542 made edit mode dispatch commands mid-turn (#286 inc1): a `/command`
  submitted during a turn goes through `CommandHandler#run_mid_turn`, gated by
  `Command#mid_turn_safe?` - the `/yolo` note-gesture hack is deleted. Bare text
  keeps the note route byte-for-byte. Design: `doc/unified_loop_design.md` .
- #541 extracted the `Poller` off `Task` (#286 inc 2a): the drain loop, spinner
  control, note read and raw-stdin hold belong to whoever polls, not to a Task.
  Mechanical, no behavior change.
- #540 renamed `Registry` to `JobRegistry` (#286): the job layer and the tool
  layer shared a bare "Registry" suffix, and the class actively owns the ONE
  fan-in queue, not a lookup table.
- #538 kept head AND tail when truncating `run.command` (issue #537): a test
  runner prints its failure block at the TAIL, which head-only truncation cut -
  exactly the "missing errors" complaint. `DEFAULT_LIMIT` 200 -> 500.
- #539 gave each dialog request a dedicated reply channel (issue #424):
  `Task#request` popped the shared inbox, so a steering note queued ahead became
  the dialog's choice and the real answer leaked to the next request. `#request`
  now opens a private `@pending_reply` queue.
## 2026-11-14
- #529 documented the registry layer before any runtime (#286 phase 0): the head
  key's task part (measured: two live tasks on one (origin, type) stream
  collapse into ONE cell) and `output: tasks_kept`'s first enforcement point.
  Naming decided: the graph node is Job, the executor keeps Task.
- #528 collapsed the two output stores into ONE OutputBuffer per run (#286
  inc6): `absorb_turn` existed only to copy between a per-Task buffer and the
  run-level `@output_log`; the drain loop is now the single main-thread writer,
  so a turn's output lands in the record a save reads.
- #526 split the OutputBuffer record into the durable tail (append-only
  immutable Entries - the half a renderer re-lays out) and the live head (one
  mutable cell per stream, `:append` vs `:replace` modes), bound into the drain
  loop, with two tail limits (memory + saved). Refs #286.
- #525 moved `HelpRenderer` into `UI` and banned the hand-built `ljust` table
  (#474 inc24): the command table, topic index and usage block state named
  fields laid out by `UI::Renderer` `:table`; a width is chars or a percentage.
## 2026-11-13
- #522 made `/ctx` a field/value `:table` (#474 inc21): `Harness#context_report`
  became `Harness#context_usage` answering the facts the compaction decision
  already computes; the row shape belongs to the renderer.
- #519 added the `:body` role (#474 inc19): `PlansCommand` was the only command
  building its own renderer; all three stores now state role + raw text and
  `UI::Renderer#body_line` renders it - one mechanism, no markdown markers
  leaking from `/memory` / `/skills`.
- #511 rendered the `/mcp` server report as a `:table` (#474 inc16): name /
  transport / target / status as named fields; the status carries either the
  tool count or the failure reason - data, not a sub-line.
- #512 turned `/clear` outcomes into verdicts (#474 inc17): a revocation that
  removed something is `:ok`, an already-empty store is `:info` (a count is a
  statement about the store, not a verdict) - the case that makes the split
  worth having, recorded in the doc.
- #513 made the `/palette` role groups a `:table` (#474 inc18): group | role |
  code per row; a nil-mapped role states `(terminal color)`.
- #521 gave `/memory` and `/plans` a `:table` listing with a number the payload
  carries (#474 inc20): `memory <N>` works like `plans <N>`; the body rule shows
  the number only when the entry was opened by number.
- #517 raised `Plans::MAX_BODY_CHARS` 8000 -> 12000 (addresses #515): every
  message quotes the constant, so one line changed everything; measured need was
  a real plan refused at 8274 chars.
- #524 made the blank line framing a turn the `:gap` role (#474 inc23): a
  `ui.puts` call is never in the record, so a replay had nothing to lay out.
- #514 renamed the emit-only methods for what they do (#474):
  `print_step_display` -> `emit_step`, `print_stats` -> `emit_stats`,
  `print_params` -> `emit_params`, `dump_verbatim` -> `emit_verbatim`.
- #516 renamed `PaletteCommand#print_roles` -> `#emit_roles` (#474); after this
  every remaining `print_*` name is accurate (measured by reading each body).
- #523 stated the TaskRunner error line and `#emit_line` as roles (#474 inc22):
  the `:kind` role with origin `task error`, and ONE router (`#status_event`)
  instead of a second direct-`ui.puts` path.
## 2026-11-12
- #498 rendered the `/mcp` tool listing as a `:table` (#474 inc6): MCP tool
  descriptions are genuinely multi-paragraph markdown; kramdown owns the cells.
- #499 rendered `/tools` as a `:table` and dropped the dead `:grouped_kv` kind
  (#474 inc7); tool names are already namespaced, so no group column.
- #500 rendered `/param` and `/session` as `:table`s (#474 inc8): `list_items` /
  `summary` return named-field rows; the #219 shared-listing invariant holds.
- #501 folded the remaining prose acks into `:note` (#474 inc9); data-source
  `:text` (help, ctx, clear) stays verbatim - its value IS its alignment.
- #505 folded the yolo denylist and mcp collision blocks onto `:bullet`
  (#474 inc10), with the correction recorded: they were NOT byte-identical -
  `:bullet` re-indents them out of the report nesting.
- #506 rendered the palette legend as a `:table` (#474 inc11); doc correction:
  the role groups were listed as alignment blocks and are not (longest line 106
  chars, nothing padded).
- #507 folded the batch-B prose lines onto `:note` (#474 inc12): nine verbatim
  `@ui.puts` lines across five commands.
- #508 rendered the grant store lists as a `:table` (#474 inc13): the ordinal is
  data the payload carries; reusing `:numbered_kv` with an empty description
  renders a dangling ` - `, so the owner chose the table.
- #509 stated the store errors as a verdict (#474 inc14): `[error]` lines in
  memory/plans/skills became `:fail` with the store as origin - a refused name
  is a hard stop, not a `:warn`.
- #510 registered `:rule` in `VERBATIM` so a rule line can be painted
  (#474 inc15): the palette always had a `rule` role but no renderer type could
  name it; `emit_role(:rule, ...)` hit the #146 untyped diagnostic.
## 2026-11-10
- #492 landed the #474 groundwork: a command report emits structure - a
  `{ title:, kind:, columns:, items: }` payload drawn from fields by
  `UI::Renderer#list_line`; the browser half is deliberately deferred. Footer
  indent is a LEVEL, not baked spaces. Design:
  `doc/output_rendering_design.md` .
- #493 added the `:kv` list kind for `/skills` and `/memory` (#474 inc1): a
  row's fields are read BY NAME, so the `columns` order never decides what a
  field is.
- #494 added `:numbered_kv` for `/plans` (#474 inc2): the ordinal is a named
  field the renderer right-aligns, not the array position.
- #495 added `:grouped_kv` for `/tools` (#474 inc3): each item is a section
  (header + rows), the registry's caching order passed through.
- #496 added `:session` for `/sessions` (#474 inc4): the separators are renderer
  layout; the same PR stripped the restating #474 comments.
- #497 replaced the bespoke `:session` kind with a generic `:table` rendered via
  kramdown (#474 inc5): the payload's `columns` array IS the schema; column
  sizing and word-wrap are kramdown's, the hand-rolled padding was removed.
- #490 fed the first unresolved text-shaped tool call back to the model (refs
  #487, option C): a call whose name matches no tool previously failed only to
  the user, so the model repeated it; a `user` message now names the ambiguity.
  #487 stays open on purpose (options A/B undecided).
- #491 restored Ctrl+C on Windows (#473): the raw-stdin hold's guard was true on
  every Windows turn but `input_pending?` does not exist there, so the hold
  served nothing and broke Ctrl+C; the hold is gated on `input_pending?`.
- #488 held a real-tty stdin in raw mode for the turn wait (#473): a cooked tty
  line-buffers, so `stdin.input_pending?` never fired and a lone keypress never
  opened the note editor on a Linux/KDE console. `raw!(intr: true)` keeps Ctrl-C
  raising Interrupt.
- #489 wrapped a markdown-off `:plan` / `:interstitial` line to RULE_WIDTH
  (#485): the markdown-ON path wrapped, the default path emitted one unbounded
  line; continuations align under the label.
## 2026-11-09
- #484 salvaged the leading array from double-encoded dialog options (issue
  #468): a model that stringified `options` AND fused the sibling keys into
  that string produced an unparseable value; `salvage_leading_array`
  bracket-scans the array out, with a sharp error when nothing salvageable
  remains.
- #472 moved the LINE BREAK to the renderer (issue #470): the `:note` role -
  unwrapped paragraphs, re-wrapped to a fixed NOTE_WIDTH (78 content cols), not
  the terminal width; a report's contiguous prose is ONE `:note` array call.
  Design: `doc/output_rendering_design.md` .
- #486 rendered a command's bad-argument usage from its HELP (#471): five
  commands carried a hand-aligned `def usage` duplicating their `HELP`;
  `HelpRenderer#render_inline` + optional `CommandHelp#form_notes` is now the
  one source. Design: `doc/command_help_design.md` .
- #477 stopped a markdown `:response` dropping angle-bracket content (issue
  #475): kramdown-ansi renders an unknown html_element to nothing - even the
  text after an inline tag. `#escape_angle` escapes `<` outside code spans; `>`
  is never escaped so blockquotes still work.
- #478 wrapped dialog notes and option descriptions to a fixed width (issue
  #476); a fitting note prints verbatim, so 72 dialog specs pass untouched.
- #483 reopened #476: the fixed 80 was a picked value, not a rule - on a
  narrower terminal the wrapped lines overflow and option titles were never
  wrapped. The dialog now wraps to the same percentage-of-terminal basis the
  plan/say markdown path uses.
- #480 rendered a steering note as `:note` (issue #479): the committed note was
  one hand-baked string whose header ran past 80 columns and whose body dumped
  at column 0, stored `:text` so the resume replayed it misaligned; now a
  `:kind` ack + a renderer-wrapped body.
- #482 dropped `rprompt` from the note editor's readmultiline (issue #481):
  Reline paints rprompt on the first visible row, gluing a copy of `note> ` to
  the right edge. A live probe disproved the buffer-vs-window theory: Reline
  tracks the window LIVE.
## 2026-11-08
- #463 regenerated this file (issue #305): dataset rebuilt with gh - 188 merged
  PRs, 124 in the horizon; the previous file declared 77, so its own lag check
  named exactly the 47 uncovered PRs. Docs-only. The gotcha a regeneration
  cannot fix: it cannot bullet its own PR.
- #465 stopped persisting the system prompt in the session file (issue #464):
  `Session#to_h` serialized it twice (`system_prompt:` and `messages[0]`), and
  resume REPLACED the freshly built prompt with the save-time one, so a
  `harness.md` edit after a save was silently ignored. `to_h` now serializes
  only `@messages[1..]`; resume rebuilds from `build_system_prompt`.
- #467 made the renderer own labels/brackets and the sink own the palette
  (issue #466): emitters state ONE role (+ origin), `UI::Renderer` decides the
  label/glyph/bracket, `UI::Palette` the color; a browser sink paints nothing;
  terminal bytes stay identical. Design: `doc/output_rendering_design.md` .
- #462 ran a tool call a model wrote as TEXT (issue #461, qwen pseudo-XML): it
  left `message[:tool_calls]` empty, so the pseudo-XML was committed as the
  final answer and the turn ended silently. `TextToolCallParser` rebuilds the
  synthetic array the tool loop runs; only the OPEN marker gates it - the safety
  is name resolution. Design: `doc/text_tool_call_design.md` .
- #460 named the DROPPED steering note on the console discard line (issue #450):
  the log line carried the text, the console did not, so the user could not tell
  which of their steering lines to resend.
- #459 replayed the tail the user SAW when a session is resumed (issue #458):
  one run OutputBuffer holds both sides (a user line is a `:user` entry, there
  is no separate echo), `replay_tail` /`restore`/`keep_tail`, `NON_REPLAY` skips
  the animated `:spinner_detail` , config `resume: replay_entries:` (30, 0 off).
  Design: `doc/output_buffer_design.md` .
## 2026-11-07
- #457 stopped hijacking Ctrl+A (issue #454): it is Reline's 'beginning of
  text', so the consent-mode key conflicted with the standard edit. The
  AUTO-APPROVE posture itself is unchanged - config-derived for the whole run.
- #456 set CI `ruby-version: '4.0'` : ubuntu-26.04 ships only the latest patch
  of a series, so the pinned `ruby-4.0.1` 404'd in 'Set up Ruby' before any test
  ran. Local `.ruby-version` untouched. Refs #455.
- #453 gave the model pixels from disk and the web (issue #451): `file.image`
  reads an image under file.read's grant rules and sniffs the type from magic
  bytes (a PNG renamed `.txt` is still a PNG); `web.fetch` keeps an image body a
  BYTE container. Design: `doc/mcp_images_design.md` .
- #452 delivered an MCP image content block to the model (issue #449): it had
  reached it as a bare `[image: image/png]` . `ToolResult` carries the bytes,
  `ImageStore` saves per session id, `ImageDelivery` decides inline / file /
  drop against three budgets, `vision:` per profile gates pixels. Design:
  `doc/mcp_images_design.md` .
## 2026-11-04
- #447 stated what the disaster floor does NOT see (issue #392, docs half): a
  quoted wipe (`sh -c "rm -fr ~/"`) is NOT flagged; `mkfs` / `sudo` payloads are
  caught by whole-text markers only. `analysis/392/repro.rb` classifies strings,
  runs nothing. Design: `doc/denylist_safe_approve_design.md` .
- #446 stopped offering a shell reserved word as an 'Always allow' grant (issue
  #148): prefix extraction exploded `for f in ...; do ...; done` into a 9-option
  wall of keyword grants. `program_token?` rejects `SHELL_RESERVED_WORDS` before
  the subcommand test, so a control-flow segment yields no candidate.
- #444 stated the scope every command-grant offer saves (issue #96, option 1):
  `grant_scope_note` describes each candidate shape - "any command starting with
  these words, whatever follows" vs "only commands starting with exactly these
  words". Matching is byte-for-byte unchanged. Design:
  `doc/command_grant_scope_design.md` .
## 2026-11-03
- #443 fixed a glob's base directory (issue #152): `file.search` and `file.list`
  cut the pattern at the first wildcard, so a brace glob asked for a nonsense
  path; `glob_base_dir` takes the leading literal segments. `/clear` gained
  forms (`clear commands` / `shell` / `hosts` / `all` ) to revoke a stored
  command prefix or web.fetch host (issue #104).
- #442 started a run with ONE recursive read+write+delete grant on the working
  directory (issue #384, `grant_workdir:` default true) and made the consent
  dialog offer the widest scope first. `.env*` , `.git/` , `.harness/` and a
  path outside the workdir are still asked for. Design:
  `doc/standing_grant_design.md` .
- #441 split the 605-line `ui/editor.rb` monolith (issue #440): each Reline
  patch is one module under `UI::RelinePatch` , and `grep "class Editor"` hits
  exactly one file. No behavior change. Design: `doc/editor_input_design.md` .
- #439 made the Ctrl+A consent toggle fire in a real terminal (issue #236):
  `key.char == 1` never matched Reline's `"\^A"` String.
  `UI::Editor.control_key?` is now shared by every intercepted control key. The
  old specs fed `key(1)` - the shape the bug expected - so they stayed green
  while it was broken.
## 2026-11-02
- #438 added `sessions.search` (issue #279): `SessionLocator#search` runs a
  case-insensitive substring over every saved session's message text and id,
  newest-first - the model finds a past session by what it was ABOUT.
  `--delete-session <id>` is a one-shot CLI action with no dialog.
- #437 made the memory note cap config-only via `max_memories` (issue #435) and
  raised the built-in default 40 -> 50. The display sites read the configured
  cap. Design: `doc/memory_design.md` .
- #436 revoked grants on the EXACT path a delete removed (issue #105):
  `FileList#revoke_grants` drops every mode and tier for that path; an ancestor
  RECURSIVE grant stays. Prune-on-nonexistent was the tempting wrong fix -
  `grant_access` deliberately grants write/delete to a not-yet-existing path.
- #434 saved the session when a run changed STATE, not only on a prompt (issue
  #188): `/model x` then `/exit` saved nothing, because `empty?` meant "no
  messages". `HistoryManager#has_pending_entries?` is read BEFORE `#save` clears
  it. A run that typed nothing still saves nothing.
- #433 scoped a steering note to the turn it was typed in (issue #430): a note
  arriving during the final-answer request leaked into the NEXT prompt as a
  phantom mid-turn note. `:late` and `:leftover` discards clear the slot and
  name the case. `/retry` KEEPS a pending note - same turn. Design:
  `doc/task_design.md` .
- #432 fixed `ui.dialog` "rejecting a valid title" (issue #427): 61 October
  rejections, none was bad JSON. An `options` blob re-encoded as a JSON string
  is parsed back, a missing title is told from a blank one and named by option
  index, and the title is model-optional.
- #431 read config secrets from ENV via a dollar-brace placeholder (issue #422):
  expansion is an identifier regex plus `ENV[name]` - NEVER eval, never ERB -
  and an unset variable raises a `HarnessError` naming it. The secret never
  reaches a session file. Design: `doc/config_secrets_design.md` .
## 2026-11-01
- #429 locked the seeded sandbox offline (follow-up to PR #428): a fresh seed
  runs `bundle lock --local` (it exits 7 with NO partial lock on an absent gem),
  so `bundle exec ruby` of the starter gems works out of the box. A fresh seed
  costs ~1.1s; the `exist?` early return 0.0s. Design:
  `doc/sandbox_gemfile_design.md` .
- #428 seeded a per-project Ruby sandbox at `.harness/sandbox/Gemfile` (issue
  #340): `CommandRunner` wraps every command in `Bundler.with_unbundled_env` ,
  so a bare `ruby` saw the box's ambient gems. Gotcha: `bundle exec` ISOLATES
  the load path - an unlisted gem is a LoadError even when installed. Harness
  seeds, the model manages. Design: `doc/sandbox_gemfile_design.md` .
- #425 made `/mcp` a report, not a toggle (issue #405): `Mcp::Manager` keeps one
  ServerState per DECLARED server; `data[:mcp_connected]` is saved with the
  session and `report_saved_session` names a server the saved conversation used
  but this run cannot reach. No live toggle (tools ride `tools_payload` , which
  #246 needs identical). Design: `doc/mcp_design.md` .
- #423 added the MCP HTTP/SSE transport (issue #402): an `mcp_servers:` entry
  may name `url:` (+ `headers:` ) instead of `command:` , exactly one (they
  reach different trust boundaries). The `mcp` gem does the protocol;
  `ServerConnection#connect` is the only place touching it. Design:
  `doc/mcp_design.md` .
## 2026-10-31
- #421 made the denylist see a path-invoked recursive-force delete (issue #417):
  `recursive_force_rm?` matched only the bare token `rm` , so
  `disaster?("bin/rm -rf /")` was false. Basename matching first, then
  path-shaped commands (`bin/rspec`) can be granted by glob.
- #419 rendered `/plans <name>` through the renderer that already exists (issue
  #416): `UI::MarkdownRenderer` , palette-seeded, same `markdown_max_width`
  basis, so a plan table is sized like an answer table; palette `none` keeps
  structure with no markers or ANSI.
- #418 fitted each spinner frame to the terminal width (issue #401): a frame
  wider than the terminal soft-wraps and the next `\r\e[2K` erases only the row
  under the cursor, leaving residue. `analysis/401/repro.rb` builds the
  worst-case live frame: 141 display columns.
- #415 made `bin/rspec` run the whole suite in parallel by default (issue #396).
  Anything WITH arguments stays serial rspec - `parallel_tests` groups by FILE,
  so one file is faster alone (dialog_spec 2.4s serial, 11s across processes).
  `PARALLEL=false` reproduces a parallel run serially.
## 2026-10-30
- #413 rendered the 9 known-degrade rescues through `ErrorText.label` (issue
  #409 Tier C): hand-built `"#{e.class}: #{e.message}"` in CommandRunner,
  `precheck_batch_safety` , `parse_tool_arguments` and friends. Typed rescues
  stay out of scope - naming a class the rescue already named says nothing.
- #412 made logger calls read without argument parentheses (closes #411): the
  cop STAYS `require_parentheses` and the five log levels join `AllowedMethods`
  - enforcement lands before the sweep. 69 single-line rewrites, 11 multi-line
  continuations re-indented, 3 safe-navigation sites kept out of a mechanical
  conversion. Design: `doc/rubocop_style.md` .
- #410 logged the frames at the Tier B crash sites (issue #409):
  `CLI#auto_save_session` logged nothing at all and `execute_tool_call` logged
  only `e.message` , so an unexpected tool crash left no backtrace.
## 2026-10-29
- #408 stopped `--list-sessions` from exiting inside `CLI#initialize` (issue
  #299): it records `@listing` and returns before `setup` , so it builds no
  Harness or session; `run` dispatches the status. Same branch moved argument
  parsing into `CLIOptions` and the idle read into `PromptReader` .
## 2026-10-28
- #407 made the protected dirs configurable (`protected_dirs:`, issue #385): the
  posture never auto-covers them, but a HUMAN grant still does - only the
  posture's auto-approval is blocked. Absent key = `[local]` , empty = nothing.
- #406 let KeepAliveHTTP reach the real socket (issue #334): since Ruby 4.0
  `Net::HTTP#connect` wraps it in a BufferedIO, so `respond_to?(:setsockopt)`
  was false and keepalive was silently never set. Unwrapped through
  `BufferedIO#io` ; the spec reads options back off a real TCPServer.
- #400 made the harness an MCP client, phase 1 (issue #48): client-only,
  tools-only, stdio-only. `Mcp::ServerConnection` , `Mcp::ToolAdapter` ; a
  server that fails to start degrades to a status note (never crashes the run)
  and a colliding name never shadows a built-in tool. Gemfile gained `mcp` plus
  `base64` . Design: `doc/mcp_design.md` .
## 2026-10-27
- #399 rendered the assistant's answer as markdown (issue #106): kramdown-ansi,
  roles seeded from `UI::Palette` so color stays owned in one place, a
  table-width cap (the gem sizes tables from terminal columns), `/markdown` as
  an OUTPUT posture with no spinner badge. Design:
  `doc/markdown_rendering_design.md` .
- #397 added the advisory `/plan` posture and the `[PLAN]` badge (issue #359
  phase 2): no tool gate, ever. `[PLAN]` shows in the spinner AND the idle
  prompt with no new plumbing - the shared badge builder PR #394 introduced.
  Design: `doc/planning_mode_design.md` .
- #395 landed the durable plan store (issue #359 phase 1): a plan must live
  OUTSIDE the message chain, because both compaction paths replace the chain
  with a summary. `Plans` is the single reader/writer, behind `plan.*` tools and
  `/plans` . Design: `doc/planning_mode_design.md` .
- #394 made the idle prompt line show `[STREAM]` (issue #387): the spinner and
  the prompt read the same posture differently. `CLI#get_command` now calls the
  same `Task.mode_badge` the spinner uses, so the tags cannot drift again.
- #393 committed the evidence for #392: `analysis/392/repro.rb` CLASSIFIES
  command strings and executes nothing. `-fr` is caught because
  `recursive_force_rm?` tests the flag COMBINATION, not a phrase; the same
  payload in a quoted argument is not flagged unless a marker word carries it.
- #391 made a dialog note carry a KIND, never a color (issue #388): `context` ,
  `warn` , `alert` , `safe` , the console choosing the hue. `context` is
  unpainted in every palette - a note is content the user must read. Design:
  `doc/dialog_colors_design.md` .
## 2026-10-26
- #390 folded both relaxations into one enum key, `command_safety_auto_approve`
  : `manual | safe | denylist | safe_denylist` (issue #389). A `safe:` verdict
  may relax the denylist floor, config-only, on the tool path only. DETECTION is
  never weakened. Design: `doc/denylist_safe_approve_design.md` .
- #386 let the YOLO posture cover file access in the workdir (issue #274):
  `FileList` had no notion of a posture, so a run asked once per candidate file
  and a `dir only` grant did not cover what was under it. The posture is a live
  lambda, so a flip applies to the next call and a resume cannot make it
  standing. Design: `doc/standing_grant_design.md` .
- #383 stopped YOLO paying for a batch safety pre-check it cannot consume (issue
  #382): measured across 4 denylisted commands x 3 postures, the check is NOT
  blocked by the denylist - YOLO's auto-approval returns before a verdict could
  be read, so the fork only cost tokens. Design: `doc/safety_check_design.md` .
- #381 made every advisory fork keep the prompt prefix on BOTH axes (issue
  #246): a chat template renders the chain AND the tool definitions, so a
  compact path sending `tools: nil` while the live turn sent 32 definitions (21
  075 B) diverged at the tools region. `analysis/246/repro.rb` judges each fork
  on both axes. Design: `doc/compaction_cache_design.md` .
## 2026-10-25
- #380 regenerated this file from merged PR bodies (issue #305): 141 merged
  PRs, 77 in the horizon against master `ccbd1ac`; the file it replaced
  declared 59, so the lag check named exactly the 18 uncovered PRs. Docs-only,
  no lib/ or spec/ touched. Gotcha a regeneration cannot fix: it cannot
  bullet its own PR.
- #379 fixed a streamed request's delta callback holding its OWN preview:
  `request_chain` built `on_delta` from the `@stream_preview` ivar its own
  `ensure` clears, so a late delta hit `undefined method 'record' for nil`
  (reproduced single-threaded, analysis/378/repro.rb). The ivar stays the main
  thread's reader handle; the callback captures this request's preview object.
- #377 made a task-thread crash diagnosable from the logs (issue #376):
  `Task#start` pushed only `"#{e.class}: #{e.message}"` as `:error_ctrl`, so no
  backtrace ever survived and every crash inside a turn was undiagnosable.
  `Task#record_task_error` logs the exception WITH its backtrace through the
  harness logger; the event is pushed FIRST so a failing logger cannot hide it.
- #375 reported a truncated answer as truncation instead of blaming the model
  (#345): `finish_reason` now rides at the TOP LEVEL beside `usage` (OpenAI
  `choices[0].finish_reason`, native `done_reason`, bare `done: true` ->
  "stop"), where each wire shape puts it; anything outside `FINISH_EXPECTED`
  warns in the log AND the console. Design: `doc/truncation_design.md`.
- #374 bound a model verdict to its command by NUMBER, never by line position
  (#344): `SafetyCheck` mapped `lines[idx] -> commands[idx]`, so one preamble
  line shifted every verdict (measured: `rm -rf /tmp/x` read as SAFE under
  AUTO-APPROVE). A bad ordinal yields no verdict, and the drop is logged.
  Design: `doc/safety_check_design.md`.
- #373 removed the last pending example: the symlink case of
  `dir_delete_tool_spec` now runs on Windows through a directory junction
  (`mklink /J`), because `File.symlink` needs developer mode. A junction IS a
  link to Ruby (`File.symlink? true`) while `File.directory?` is also true - the
  reason the tool checks the link predicate before `File.directory?`.
- #372 stopped a nil Session reporting a successful delete/rename as a failure
  (#335): `@session&.file_cache.clear(path)` guards only the NEXT send, so the
  file was already gone when the raise reached the model as an error. The cop
  that prevents it, `Lint/SafeNavigationChain`, had ALREADY found both sites -
  `.rubocop_todo.yml` excluded those very files, so the entry is now gone.
- #370 added `web.fetch`, the second network surface, with guards the model
  cannot widen: a host grant only says the host may be ASKED for, for ONE exact
  host (`example.com` never covers `evil.example.com`); `WebFetcher` resolves
  ONCE, connects to the address it checked, refuses loopback and private
  ranges, stops at the byte cap. Design: `doc/web_fetch_design.md`.
- #369 stopped the spinner looking FROZEN while a streamed model writes a tool
  call (#368): the fragments reached the harness and were dropped, so the tail
  sat on the last reasoning sentence while the rate decayed. `feed` now reports
  `tool_call_names` for ANY chunk carrying them - names only, never arguments -
  the preview keeps them sticky and the phase line carries no rate.

## 2026-10-24
- #367 made the spinner name the tool that is RUNNING: nothing re-pointed the
  detail for a tool round, so during a 40-second `run.command` the line still
  read as if the model were generating. `Harness#announce_tool_call` names the
  tool before `Tool#execute` (arguments are NEVER shown on a one-line spinner);
  `CommandRunner#announce_run` swaps in the command's handle for the child.
- #366 fixed four independent defects on the spinner line (issue #364): the rate
  slot jumped up to 4 characters between frames (`9.0` rendered as `9`), `\r`
  left the previous frame's tail, the cut marker glued itself onto the answer's
  own dots, and a truncated tail was 63 wide for a 60-char budget. The rate got
  a fixed column, every frame erases, and `MAX_TAIL` counts its marker.
- #363 added memory the model maintains itself (#10): `Memories` is the only
  reader and writer of `.harness/memories/`, behind `memory.list` / `read` /
  `add` / `delete` and `/memory`. A memory names a note NAME, never a path, so
  the store cannot become a general writer inside `.harness/`; nothing it holds
  is injected into the system prompt. Design: `doc/memory_design.md`.
- #361 put a tok/s rate ON the spinner line (#285): `StreamPreview#live_rate`
  measures it where the deltas arrive, its clock taken on the FIRST delta
  (prefill produces no text, so a rate from before the answer started is not a
  generation rate). `~` means the HARNESS estimated it, `(last)` means the
  number describes a FINISHED request; nothing measured, nothing shown.
- #360 captured the server-reported performance of a response (#251):
  `cached_tokens`, the llama.cpp `timings` object and Ollama's
  `prompt_eval_duration` / `eval_duration` were on the wire and thrown away.
  `LLM::UsageStats` normalizes them; a prompt rate divides the UNCACHED tokens
  and per-request rates are never summed. Design: `doc/llm_stats.md`.
- #358 gave Ctrl+G to an external editor for the buffer being typed (#298): a
  KEYBOARD shortcut, not a slash command - a command runs after the read returns
  and can only see what was SUBMITTED. `UI::ExternalEditor` spawns argv words,
  never a shell, and closing the editor leaves the text as the DRAFT. Design:
  `doc/external_editor.md`.

## 2026-10-23
- #357 made `verify.rb` report the changelog's LAG instead of failing on it: a
  regeneration is always behind the merged-PR list, so PASS had only been
  reachable with a dataset frozen at the file's own writing time.
  `declared_horizon` + `lag_of` tolerate exactly the newest `horizon.size - N`
  PRs, so a hole in the middle (the #205 bullet deleted) still FAILS.
- #356 made `file.search` validate an INVALID regex instead of raising (#346):
  the exception escaped the tool and the model read the generic
  `execute_tool_call` rescue string, indistinguishable from a harness failure,
  so it retried the SAME pattern. The answer now names the rejected pattern, and
  the search half sits in the rescue's `else` - it never starts the file walk.
- #354 normalized the `harness.md` rules read at its boundary (issue #341):
  `File.read(project_file).strip` raised `Encoding::CompatibilityError` at
  startup, before any session state existed, and the same read runs again at
  every prompt. `TextNormalizer` now touches the bytes first, and a repair is
  NOT silent: the count of replaced bytes is named in the log and the banner.
- #353 extended the 2026-10-23 section with the bullets the previous runs had
  left out (#350, #351, #352) and corrected the preamble's doc-pointer count:
  three CONSECUTIVE runs had each left their own PR's bullet behind, because a
  number is absent from a dataset of merged PRs at generation time. Docs-only;
  every older date section stayed byte-identical.
- #338 added written-down procedures: `.harness/skills/<name>/SKILL.md`, read
  only by `lib/skills.rb`, surfaced as `skills.list` / `skills.read` / `/skills`
  - a skill body NEVER enters the system prompt. A name must be ONE path
  segment; `.env*` stays blocked in the zone. Design: `doc/skills_design.md`.
  Specs: skills_spec, skills_read_tool_spec, skills_command_spec. 1518 -> 1583.
- #350 appended the #338 bullet the generation rule had left out: that run
  measured its horizon against its own branch, so the PR that introduced the
  rule had none in the file it generated. Gotcha: a regeneration cannot bullet
  its own PR (the number exists only once the PR is opened) - the NEXT run
  absorbs it. Check: verify.rb with --against, run twice.
- #351 stopped a denylisted command printing its full text twice (issue #349):
  the pre-dialog refusal line already names it, so `execute`'s flag
  `auto_approved:` became `full_shown:` and the denylist branch sets it too. A
  plain dialog-approved run keeps the full text - for it the outcome line is
  its only trace. Evidence: analysis/349/repro.rb. 1583 -> 1584.
- #352 normalized the prompt-file read: `read_system_prompt` returned File.read
  as-is, so a --system-file with invalid bytes became the FIRST message of every
  chain and died later in JSON.generate - the request body AND the session save
  (issue #342). harness.md is the one prompt read still unnormalized (#341).
  Design: `doc/encoding_design.md`. Suite 1584 -> 1586.

## 2026-10-22
- #348 tracked `analysis/<n>/` (`repro.rb`, `measure.sh`) for committed
  per-issue evidence, because `tmp/` is gitignored and a keep zone can never
  hold quotable evidence. First content: the repros of #341-#346, each with its
  expected output in its own header. Gotcha: `analysis/*.rb` is rubocop code.
  Design: `doc/sensitive_paths_design.md`. Suite 1513 -> 1518. Merged rebase.

## 2026-10-20
- #329 streamed LLM responses as a TRANSPORT decision per request
  (`BaseBackend#chat(stream:, on_delta:)`); a backend holds no posture, so the
  advisory calls stay buffered. New pieces (StreamReader/Decoder/Accumulator/
  Preview), `/stream [on|off|status]`, spinner `[STREAM]`. A streamed request
  re-sends only while nothing arrived. Design: `doc/streaming_design.md`.
- #331 exempted a scratch zone's nested `.git` from the sensitive guard: inside
  `tmp/scratch/<n>/` or `tmp/keep/<n>/` a nested `.git`/`.harness`/`.env*` is no
  longer sensitive (`<n>` required). `FileList#sensitive?` is the single
  decision point. Design: `doc/sensitive_paths_design.md`.
- #333 printed an auto-approved `run.command` once: the outcome line names it by
  `command_handle` instead of repeating the full text (the approval line keeps
  it as the consent posture trace, per issue #221). Specs: 4 new examples.
- #336 spec'd the mirror-missing tier-A classes: 29 new spec files (12 tools, 11
  commands, plus Command/Tool/ToolRegistry/GitRunner/UI::Console). Re-measured
  35 mirror-missing files, not 36. Suite 1240 -> 1513 (+273), 3 pending.

## 2026-10-19
- #328 asserted the command registry equals the command classes (test-only drift
  guard, issue #327).
- #326 split `/help` into data and renderer; the listing is generated from the
  registry (issue #323). Design: `doc/command_help_design.md`.
- #322 output roles, `UI::Renderer`, named palettes and `/palette` (issue #303,
  first step of #146). Design: `doc/output_rendering_design.md`.

## 2026-10-18
- #320 decided line endings from file BYTES, not a text-mode read (issue #318).
  Design: `doc/file_editing_design.md`.
- #319 split scratch areas into `tmp/scratch/<n>/`, `tmp/keep/<n>/` and the
  owner's `local/` (issue #317); both zones are gitignored and local.
- #308 ran rubocop with loosened defaults and enforced the house rules in CI
  (issue #302). Design: `doc/rubocop_style.md`.

## 2026-10-17
- #301 mid-run `/resume` rebuilds a FRESH Harness via `CLI#setup` (#280).
- #297 `CLI#setup(resume_id:)` carries the heavy construction so it can re-run
  (#282).
- #296 recorded the development environments. Design: `doc/dev_environment.md`.
- #293 stopped git's auto maintenance from racing a spec's tmpdir cleanup
  (issue #292).
- #291 `dir.delete` deletes a whole tree and logs every path (issue #290).
- #289 turn elapsed time shown in the spinner (issue #277).
- #288 the compact per-request spinner line (issue #271).

## 2026-10-16
- #287 each LLM request announces its own spinner line (issue #283). Design:
  `doc/task_design.md`.
- #284 made the comment rule enforceable and stripped its offenders (#281).
- #278 resolved the session id before constructing Harness, new SessionLocator
  (issue #276). Design: `doc/session_file_cache_design.md`.
- #273 fixed the first prompt's nil-logger crash when nothing logged first
  (issue #270).

## 2026-10-15
- #272 stopped `TextNormalizer` from destroying multi-byte text from the child
  pipe; a BINARY tag is a BYTE CONTAINER (issue #268). Design:
  `doc/encoding_design.md`.
- #266 added the YOLO consent posture with the disaster denylist (issues #221
  and #254).
- #265 fixed README / harness.md drift against the actual code (issue #264).
- #263 removed the obsolete dry-run mode (issue #262).

## 2026-10-14
- #261 made the user home the default config location (issue #260).
- #259 recorded read-boundary encoding normalization in harness.md (issue #257).
- #258 normalized externally-sourced text at every read boundary (issue #257).
- #256 recorded the post-merge local branch-deletion habit in harness.md.
- #255 ran `/compact` on a Task thread (issue #253).
- #252 offered the short prefix alongside the full invocation (issue #249).
- #250 checked the allowlist before the model safety call, pinned by spec.
- #248 added per-attempt request/response stats in the LLM log.

## 2026-10-13
- #247 skipped the safety-check call for allowlisted commands (issue #241).
- #245 `require_relative` hotfix in `command.rb` (follow-up to PR #243).
- #243 extracted the shared `TaskRunner` wrapper (issue #235 follow-up). Design:
  `doc/task_design.md`.
- #239 ran the `/retry` re-send on a Task thread (issue #235).
- #234 added a model self-check for unapproved shell commands (issue #224).
- #232 turned the system prompt into a file reference read on demand (#223).

## 2026-10-12
- #230 added elapsed-time display with minutes + configurable
  `max_tool_iterations` (issue #226).
- #225 added session-level model parameter overrides, `/param` (issue #219).
- #222 anchored the live context estimate to the server-reported count (#216).

## 2026-10-11
- #217 made the config own LLM params with per-backend wire shapes (#215).
- #215 split the LLM client per backend API type so `num_ctx` is honoured
  (issue #197).
- #213 made multiline input submittable on a remote host via Windows Terminal
  (issue #198).
- #212 moved session JSON into the session dir (issue #207).
- #211 resumed mid-loop after a failed request (issue #208).
- #210 added multiline steering notes and dialog free text via UI::Editor
  (issue #198 phase 4).
- #209 routed the idle prompt through `UI::Editor` multiline (#198 phase 3,
  #91). Design: `doc/reline_cursor_and_enter_handling.md`.

## 2026-10-10
- #205 made `run.command` kill the process tree on timeout (issue #202).
- #204 recorded in harness.md: never commit directly to master.
- #203 added the dialog choice line via UI::Editor on a real tty (#198 phase 2).
- #201 no-reader steering via keypress peek + the Reline note editor (#198
  phase 1).
- #196 added mid-turn steering notes: type a note while the model works (#36).
