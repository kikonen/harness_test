# Thread-safety audit: violations beyond the #615 scalars

Verified 2026-12-24 against master `a1a902b`. Method: four read-only audits, one
per surface (job system, event/drain pipeline, persistence, peripheral threads),
each briefed against the "Thread ownership" section of `doc/task_model_design.md`;
the headline claims were then re-checked against the code by the main session.
Investigation only - no fix attempted. Branch: `analysis/615-thread-audit`.

Commissioned after #615 (which recorded the two unguarded `Job` scalars as
knowingly GVL-safe) to ask: are there OTHER thread-access violations - new ones,
or ones the earlier analysis missed? Four distinct violations were found and each
is filed as its own issue so none is lost:

- **#822** - the session save can be written by two threads at once (regressed chain on disk)
- **#823** - the stale-status repair can clobber a finished job back to pending
- **#824** - the worker reply channel (`@pending_reply`) is an unguarded three-thread handshake
- **#825** - `agent.spawn` posts the round before the peer handle is assigned

## Threading model (confirmed)

One main drain thread (`MainLoop`; in ACP mode the bridge's drain threads) plus one
`Worker` thread per job. Every worker event fans into the registry's ONE
`Thread::Queue` inbox; the drain is its only reader. MRI's GVL is assumed: a single
ivar read or write is atomic, so the real risks are interleaved compound
operations, check-then-act whose action has an external effect, and stale reads
with wrong consequences. `@jobs` is copy-on-write under `@jobs_lock`;
`@peer_deliveries` under `@deliveries_lock`; the staged window is claimed per
worker via `EventQueue#claim_worker_step`. Queues are per-Job and never closed or
replaced, so "push while close/replace" cannot happen; a dropped job's events are
discarded at record time (`job(id)` nil -> return).

## The four violations

### #822 - save-path double writer (the most severe outcome)

A job's `messages.json` / `session.json` can be written by the MAIN thread
(`SystemSaver#save_run` / `ask_busy_worker?`, `Job#save_finished_chain`, exit
save, `/save`) AND by the job's own worker (`:save` ask -> `Worker#perform_save`,
`maybe_auto_save`) at the same time. The only guard is a `turn_live?` sample,
which is not a claim: a staged `:submit`/`:relay`/`:save` makes an idle worker
start mutating, and `perform_save` never sets `@turn_live`. Two `File.write`s on
one path (O_TRUNC, can straddle a GVL switch) can interleave, or main's older
snapshot can land last - a REGRESSED chain on disk that the next tick never
corrects. The disk-bytes dedupe is itself a non-atomic check-then-act and does
not protect. The failure is PERSISTENT, which is the case #615's "one-frame
flicker" framing mis-states. Fix: route the write to "worker owns the file"
unconditionally, or a per-job save lock.

### #823 - `@status` check-then-set loses a terminal state

`@status` is written by the worker (`mark_running`, `reopen`,
`repair_stale_status`) and by the main drain (`finish`). #615's single-ivar
atomicity covers the individual accesses, but there are unlocked compound
check-then-set paths: `repair_stale_status` (`restore_status(:pending) if
running?`) vs `finish` (`return nil if finished?` then `@status = :finished`). If
`finish` lands between the worker's `running?` read and its `restore_status`
write, `:finished` is clobbered to `:pending` - terminal state lost, job never
trimmed. The ordering comment meant to prevent this is false: `run_round`'s
ensure sets `@turn_live = false` BEFORE pushing `:done` (worker.rb:373-380), and
the park gate `@job.running? && @turn_live` then lets a held steering note
re-dispatch as a full turn. Corroborated by three audits. Fix: order the repair
against `finish`, or lock the transitions.

### #824 - `@pending_reply` is an unguarded three-thread handshake

`Worker#@pending_reply` has a create -> pop -> nil lifecycle touched by the
worker (`request`, `respond`), the main thread (`answer_owed_requests`,
`respond`), and the ACP threads (`Bridge#answer` / `#decline_request` ->
`worker.respond`), with no lock. Outcomes: `nil.pop` NoMethodError; a dropped
answer into an abandoned queue; and a late dialog answer MISROUTED into the job's
own chain as a peer message (the `awaiting?` check-then-act falls to
`@job.deliver`). It is a third cross-thread structure the "Thread ownership"
section never names. Fix: guard the handshake, or make the reply channel
worker-owned and only-nilled-by-the-worker.

### #825 - `agent.spawn` posts the round before the peer handle is assigned

`AgentSpawnTool#execute` captures the local `peer` in the task block;
`JobRegistry#spawn_job` posts the `:task` round (`submit_block`) before returning,
and the parent assigns `peer =` only from that return. The child can run the round
before the assignment lands -> `SubAgent.new(job: nil)` -> NoMethodError, a
half-dead peer. The in-code safety comment is unsound (it guarantees the job is in
the registry, but the block reads the local). Fix: pass the job via the event /
build lazily from the handle, not the captured local.

## The cross-cutting gap the #615 analysis missed

The four violations are instances of one framing gap. #615's rule - "a single ivar
access is GVL-atomic and safe; a compound operation or a pair gets a lock" - is
correct but incomplete:

1. **It does not cover check-then-act whose action has an external effect.**
   `turn_live?` is a single "atomic" ivar, but gating a cross-thread FILE WRITE on
   it (#822) goes stale, and unlike #615's `@awaiting` example the stale state is
   NOT corrected next tick - it persists as a regressed `messages.json`. The
   atomicity claim is true and still useless here.
2. **"Worst case is a one-frame flicker" mis-states the save path**, where the
   worst case is a torn or older chain surviving the run (#822).
3. **The scalar list is incomplete for `@status`**: it carries compound
   cross-thread ops (#823), not just single reads/writes.
4. **The doc names only `@jobs` and `@peer_deliveries` as shared mutable state**;
   `@pending_reply` is a third, touched by three threads (#824).
5. **`claim_worker_step` / `@admitter` is presented as enforcement but is
   best-effort**: `@admitter ||= Thread.current` (event_queue.rb:210) is not
   atomic, and the release after `Thread#kill` is unsynchronized (worker.rb:478 -
   `alive?` can read true post-kill, so the claim is never released and a rebuilt
   worker raises on its first staged step).
6. **ACP mode broke the "main drain is the only writer / only responder"
   invariant without re-auditing it**: `Bridge#steer` writes an OutputBuffer
   outside the drain lock (two threads, one buffer); connection threads call
   `worker.respond`; `Bridge#load_session` builds a job without the turn lock.
7. **`SystemSettings` is a run-global mutated cross-thread with no lock**:
   `safety_verdicts` read-modify-write from two worker paths
   (command_runner.rb:271-273, tool_call_runner.rb:238) and `add_mcp_servers`
   check-then-act from concurrent `session/new` dispatch threads
   (system_settings.rb:163).
8. **One-writer-per-Chain (#801) is a convention with no enforcement**; the #802
   freeze is a mitigation that turns a lost update into the only remaining failure
   mode if that convention ever breaks.

## Key risks (not filed as violations)

- **ACP liveness**: `Connection#request` has NO timeout - one client that stays
  connected but never answers `session/request_permission` deadlocks ALL sessions
  via the global `turn_lock` / `drain_lock`. (Serious; candidate for its own issue.)
- ACP `set_config_option` -> `switch_profile` takes no turn lock (a worker can
  read an inconsistent old/new ModelConfig mix mid-request).
- `@worker` `reopen` check-then-act (can flip finished -> running mid-stop;
  self-heals); `agent.send` `finished?`-then-`deliver` vs a concurrent close
  (orphaned value, un-trimmable peer).
- Latent traps with no production caller: `Job#take_value` (a main-thread reader
  on a worker-owned staged window), `Worker#poll` (would steal drain events),
  `@pending_signal` (dead state, stale comment).
- `FreezeWatchdog#thread_notes` has no per-thread rescue (one bad `backtrace`
  empties the whole diagnostic dump); `stop`'s `kill` can land mid-`File.write`.
- `Bridge#stop_reason` reads `@cancelled` without `@sessions_lock` (mislabels a
  stop reason); system_record.rb:84 commits `@last_system_payload` before the
  write completes (a failed write poisons dedupe); `session_file_cache` `@digests`
  `dup`-vs-insert can drop a digest.

## Sound (verified OK)

`@peer_deliveries` (every access under `@deliveries_lock`); `@jobs` / `@next_id`
copy-on-write under `@jobs_lock` (replace-not-mutate, id under lock, retire
outside); the inbox `Thread::Queue` (single reader); MainLoop loop state
(main-thread only; no tool holds a ui/console reference); the worker output path
(`Worker.emit` / `puts` / `push_event` -> registry queue; workers never touch
stdout); the MCP connection pool (size-1 `Thread::Queue` serializes per server);
the command_runner child reader (join gives happens-before); `llm/stream_reader`
and `ui/spinner` (run no thread); the dialog handoff (the reply channel is
separate from the note inbox); `elicitations` / `permissions` (stateless, fail
safe); `SessionLogger` (`@loggers_mutex` + Logger's mutex, one Logger per path);
`history_manager` (main only); `compact_archive` / `result_spill` (job's own
worker); Chain serialization (frozen array + COW, #802 - no torn JSON).
