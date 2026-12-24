# The task model: the registry layer (issue #286 phase 0)

Design notes for the flat task list and the layer that owns it. Verified against
master `97e7d94` (2026-11-14). Increment 1 built the shape in code: `lib/job.rb`
(Job) and `lib/job_registry.rb` (JobRegistry), plus the minimum wiring - the main turn is
registered as job #0, so the run record is job #0's buffer. Increment 2 wired the
executor: a host AWAITed the foreground job on the registry (increment 3 moved the
await into `MainLoop#run_turn` and deleted `TaskRunner`), a
job's task reads the ONE queue instead of its own outbox, and the input path is
the same read for the idle prompt and a mid-turn note (`lib/input_path.rb`). No
run builds a JobRegistry for a job other than #0 yet.

Cross-refs: #286 (this), #324, #146, #414, #181, #40, #238, #248, #300.
Buffer parts and keying rules live in `doc/output_buffer_design.md`; the single
turn loop in `doc/worker_design.md`.

---

## Naming (owner decision, 2026-11-14)

Superseded by the owner's 2026-11-28 decision recorded below; kept because the
rest of this doc uses the names it chose.

- **Job** - the node in the flat list. Has an id, a kind, a status, dependencies,
  its own buffer and its own inbox. Its events go to the registry's ONE queue.
- **Task** - kept the name then. The executor that runs a Job in the foreground
  and renders to the console.

`Thread.current[:harness_task]`, `Task.current` and the dialog
routing all resolve to the executor, so nothing had to be renamed. The registry
holds Jobs.

## Naming, renamed (owner decision, 2026-11-28)

The class is now `Worker` (`lib/worker.rb`), and the ambient protocol follows it:
`Worker.current`, `Thread.current[:harness_worker]`, `Worker.emit`, `Worker#poll`.
"Worker" names the thread that runs a Job's rounds, which is what the name is
for - it is async, "Task" does not say so. The event origin label `:task` and the
historical `TaskRunner` mixin name are NOT renamed. The renderer,
spinner, console and input path left the class for MainLoop in the same step, so
the 2026-11-14 wording "the executor ... renders to the console" no longer holds.

## The registry (owner, 2026-11-14)

The CLI (main thread) owns the JobRegistry. It holds the flat list of Jobs and is
the single poller: it polls over ALL jobs, and when a job has pending events it
updates that job's buffer. It is the only code that touches console and stdin,
which is what makes dialog routing conflict-free even when several jobs run
concurrently.

Jobs run concurrently and emit events concurrently, so the poll loop is the only
place that turns an event into a record entry. A job thread never writes a stream
and never writes a buffer (the single-thread I/O rule, unchanged).

## One buffer per Job (owner, 2026-11-14)

Each Job has its OWN buffer. The registry does not share one store across jobs,
so the harness' role as the buffer's temporary home (issue #286 increment 6) ends
here: the registry owns the buffers.

Consequence for the head key: it stays `(origin, type)` INSIDE each buffer. The
job is not a field in `@head` - the job is supplied by WHICH buffer the cell
lives in. Measured (analysis/286/repro.rb): over one shared buffer, two jobs
writing the same `(origin, type)` stream collapse into ONE cell and their text is
concatenated; over per-job buffers the same two writes stay two cells. Per-job
buffers are what prevent the collapse, so the key does not gain a third field.

The registry's view of a live stream is `(job, origin, type)`, where `job`
selects the buffer and `(origin, type)` is the key inside it.

## Foreground (owner, 2026-11-14)

Exactly one buffer is ACTIVE at a time - the foreground job's. The foreground job
is REMEMBERED in the session, so a resumed run restores which buffer was active.

- Output emitted from the main thread (command reports, status lines) goes into
  the FOREGROUND buffer. That is the single writer rule from increment 6, now
  reading the foreground buffer rather than a run-level one.
- A foreground switch is a question of which job's head is shown, because each
  job already has its own head and tail.

## Input: the note and the prompt are the same thing (owner, 2026-11-14)

There is no separate steering-note mechanism. The initial prompt and a mid-turn
note are ONE input path, and the editor is reached the same way the poll loop
reaches it today: the loop peeks, and once the user starts typing the loop falls
into the edit state. The main thread runs this poll loop constantly, so the edit
state is a state of the poll loop, not a feature of the turn.

The rule that made the current single-slot hack work (latest line wins) only
holds because there is one foreground job. With several jobs, an input event is
routed to a job's inbox. A new steering input overrides a pending note-event ONLY
if that pending event is itself a note-event; if any non-note event arrived in
between, it does not override - it queues behind it. (Owner rule, preserved
exactly.)

Commands the model requires, in the initial design:

- list pending jobs;
- switch the foreground job at any point.

## Dialogs (owner, 2026-11-14)

A job that needs a dialog posts a request; the registry shows it, because only the
registry reads stdin. When the requester is a background job the dialog carries a
bit of context from that conversation, so the user knows what they are being asked
about.

Initial design: dialogs requested by a BACKGROUND job are denied - EXCEPT grant
dialogs, which cannot be denied, because denying them would prevent the job from
working at all. So the consent path stays live for background jobs; the other
dialog kinds are refused with an answer the job can act on.

## Dependency: the response goes back to the requester's inbox

When job A started job B to get a result back, that result is delivered to **job
A's inbox** when B completes. This is the same primitive for a sub-agent return, a
command handle, and a timer fire - a dependency edge is a precondition, not a
message-passing feature. A job's inbox is its own; nothing is shared.

## Message return: order-free, and reusable for a live conversation (2026-12)

The result-return path must serve TWO shapes without a rewrite: a one-off sub-agent
that answers once, and two long-lived agents that keep their own context and exchange
messages back'n'forth. Designing only for the first forces the rewrite the owner wants
to avoid, so the substrate is built for the second.

**Ordering is already solved by fan-in** (section above): every job pushes onto the ONE
registry inbox carrying its job id, so cross-job order is push order - a total order, no
per-job select/poll. "Results arrive in any order" is just "next arrival". A second queue
per pair of conversing jobs would BREAK the total-order invariant and is not the design.

**How a value reaches the model is the decision that decides everything.** Two routes:

- **Tool-return (blocking request/response):** the tool call waits for the value and
  returns it as the tool result. Natural for a one-off explore, but it freezes the asking
  worker, so it can NEVER be how a live agent receives a peer's message. Not the substrate.
- **Inbox-as-context (async):** a delivered value is injected into the job's conversation
  at the next request boundary, exactly like a held mid-turn submit (`TurnRunner` claims
  `Job#take_held_notes` before the request leaves). This is what makes back'n'forth work.

Build inbox-as-context as the substrate; tool-return becomes a thin wrapper over it (a
one-off explore is "deliver the child's result while the parent happens to wait"). Same
primitive for both, so one-off -> conversational is not a rewrite. `Job#take_value` (the
drain-a-delivery reader) exists for a job with no turn to claim with and has no
production caller yet.

Step A built the substrate: `agent.explore` (`lib/tools/agent_explore_tool.rb`) starts a
read-only `sub_agent` job through `JobRegistry#spawn_job` and returns its handle at once;
the child's work runs as a `:task` round on the child's own worker, its findings come back
as the job's `:done` result, and `Job#finish` delivers that result into the requester's
inbox. The TOOL LOOP IS NOT the sub-agent's own: `lib/sub_agent.rb` is a thin orchestrator
that hands the instruction to the SHARED turn engine (`SessionManager#run_prompt` ->
`Harness#call_llm` -> `TurnRunner`) with two per-turn overrides - its own iteration bound
and a buffered request - then clamps the findings. So a sub-agent logs tool calls, compacts,
saves and reaches a dialog exactly like a foreground turn, on its own chain.

**Correlation id - settled (Step A code).** `Event` carries `from:` and `correlation:`,
`QueuedEvent.build` passes them through, and `Job#deliver(value, from:, correlation:)`
fills `from` with the sending job id (defaulting to the receiving job's `requester_id`).
The id rides on the event harness-side; what the model sees is the SENDER named in the
injected text (`Job::PEER_MESSAGE_PREFIX` + `job #N`), not model-visible addressing. A
reply to a specific ask is the next increment's job - the field is on the event so it
needs no rewrite.

**Keep-open lifecycle - settled (Step A code), and it is counted on the RECEIVER.**
`Job#finish` stays once-only. A finished child's result is a `:deliver` onto the
REQUESTER's queue, and the requester keeps a counter of deliveries it has not injected
yet (`Job#pending_peer_deliveries`, incremented in `#deliver`, decremented by
`#take_held_notes`). `JobRegistry#retain` refuses to drop a job that is
`live_peer?` - it has unread peer deliveries, or it is `awaiting?` a reply. The rule is
stated where the value sits: a requester the registry already dropped has nobody left
to read it, so nothing holds a finished child open forever. No new job state was
needed: the keep-open fact is about the conversation, not about the job's own status.

**The claim point is `Job#take_held_notes` and it is ONE point.** It admits arrivals,
selects `:submit` and `:deliver` from `EventQueue#snapshot`, and drops them by identity
(`EventQueue#drop_staged`) so the arrival interleaving survives. It returns
`[text, kind]` pairs - kind `:note` (the user's own line) or `:peer` (another agent's
message) - and `TurnRunner` injects them under different headers (`Message from another
agent (mid-turn)` vs `User note (mid-turn)`). `Job#take_value` stays the reader for a
job with NO turn to claim with (a main-thread poll over a finished peer's answer);
a live turn never uses it.

**ONE point, TWO sides (the Step A field-test fix).** A turn that answers in ONE
request after its tool call has no next request boundary, and a job that is IDLE when a
delivery arrives has no turn at all - the held value then sat until the next prompt
discarded it. The idle side of the same claim: an idle worker whose
`Job#pending_peer_deliveries` is positive posts itself a `:relay` round
(`Worker#relay_round_event`), whose block is `SessionManager#run_peer_messages`; that
round claims via `Job#take_peer_messages` - deliveries ONLY, so a held submit the user
typed stays a turn of its own - and answers the messages as a turn. The `:relay` round's
`:done` carries `round: :relay` and `JobRegistry#record` exempts it from finishing the
job (a relay owes no result; closing the job on it ends an open conversation). A
leftover peer message is reported by `Harness#report_unread_peer_message`, never as a
discarded user note.

Not yet decided (tracked, not blocking the substrate): the context budget for injected
peer messages (must stay bounded or the design defeats its own compaction-reduction
goal), and dialogs raised by a live peer (issue #609). The blocking-vs-handle question
is decided: `agent.explore` returns a handle and never waits (see Phase 1 below).

## Launch: how a job was started is a CAPABILITY, not a flag (Step B, 2026-12)

A job carries THREE orthogonal facts about itself. They were easy to collapse into one
another, and that collapse is the mistake this section rules out - it is what makes a
future sub-agent TYPE or nesting an addition rather than a rewrite of the lifecycle.

1. **kind** (`Job::KINDS`: main/sub_agent/command/timed) - the job's ROLE, which selects
   its tool manifest (`config/tool_manifests.yml`). `sub_agent` means "restricted,
   read-only tool set". It answers *what the job may do*.
2. **launch** (`Job::LAUNCH_CAPS` keys: explore/spawn, or nil) - HOW the job was
   started, which fixes its lifecycle CAPABILITIES. It answers *how long the job lives*.
3. **type** (`Job#type`, nil = the kind's own entry) - a variant WITHIN a kind, naming an
   entry of `config/tool_manifests.yml`. It answers *what this job may do* below kind,
   in that one table. `:sub_agent_writer` is the row that lets a peer write (#731).

"A sub agent" and "a conversable job" are therefore NOT two kinds of thing - they are two
of these three properties of the same job. `agent.explore` makes a `sub_agent` (role) that
is one-off (launch); `agent.spawn` will make a `sub_agent` that is conversable. Same role,
different lifetime. The extension the owner wants - "different TYPES of sub agents, more
come later" - is a new row in `LAUNCH_CAPS` (and, for type, a new row in the type->manifest
table), never an edit to `JobRegistry#record`/`retain` or to the kind axis.

**The instruction is a FOURTH fact on the job: its mission.** The three above say what a
job is and how long it lives; none says what it was ASKED to do, and that text lived only
in the chain - a compaction left the parent unable to name its own tasks. `Job#mission`
carries the instruction the launcher was given (`spawn_job` passes it to the builder) and
every view reads it from there: `/jobs`' mission column, the same column in `/jobs history`
(a job trimmed past the cap reads it off its history record, captured at trim like the
stats), and `agent.list`'s `mission=` cell. The parent's `@peer_asks` stays as it was - it
labels an incoming answer with the ask it answers, the LATEST ask, not the mission. The
mission rides `job.json` the way kind/launch/type do, so a resumed run rebuilds the job
still naming what it was asked.


**The TYPE seam is filled in for divided work (#731): the writer is a ROW, not a flag.**
`agent.explore` / `agent.spawn` take `write: true`; the launcher names the manifest row
that means it (`:sub_agent_writer`), and `HarnessFactory` narrows the job with
`job.type || job.kind` - one lookup, no tool list in code. Its own row rather than a
widening of `sub_agent`, so a reading ask stays read-only and "what may this peer do"
has one source. The type rides the job's record, so a resume rebuilds it.

Two facts are not the tool list itself and are READ from the same table through
`ToolManifest#admits_tool?`: a job whose manifest admits `file.write` is built on the
FileList of the job that asked for it - its own list is empty, and a grant dialog can
never be denied for a background job (#609) - and its identity block says so. Protected
dirs and the sensitive-name block still apply to what it inherits.

**capabilities are read as PREDICATES, never as a raw flag or the kind.** Today the only
capability the lifecycle branches on is `closes_on_done?`:

```ruby
LAUNCH_CAPS = {
  explore: { closes_on_done: true },   # agent.explore: run once, answer, close
  spawn:   { closes_on_done: false }   # agent.spawn:  answer, stay open for the next msg
}
```

A launch with no row (a legacy/CLI job) falls back to `closes_on_done: true` - the behavior
every job had before Step B. A stays-open job is never `:finished` by its own round, so it
never enters the finished/trim set, which is why the retention cap needs NO conversable or
liveness test (the earlier worker-liveness key was the wrong discriminator and was reverted).

**Model routing follows the same axis (issue #630).** Which model profile a sub-agent
STARTS on is keyed by `launch`, the same axis that fixes its lifetime - not by a
model-level choice. Config `sub_agents.models` names a profile id per type (`explore` /
`spawn`, plus `default` for any sub-agent whose launch has no row);
`HarnessFactory#build_for` reads it when the job is fresh and applies it through that
job's `SessionManager#apply_profile` (the exact `/model` path, so the profile carries its
own context window / reasoning / sampling). The launch kind is the right axis because it
is what drives the model choice (a cheap researcher vs a conversable peer); a deeper nest
could later read a cheaper profile via the same map. A bad profile id warns and falls back
to the run profile rather than crashing the spawn, and a resumed sub-agent keeps the
profile its own session saved.

**Parameter overrides ride the same axis too (issue #714).** Naming a whole second
profile just to move one value (typically `num_ctx` for a researcher) is heavy - a
full copy of id/model/url/sampling that must be kept in sync. Config
`sub_agents.params` instead maps the same types (`explore` / `spawn` / `default`) to a
small parameter mapping keyed by the `/param` names, and `HarnessFactory` applies it
through the job's own `SessionManager#param_overrides` (the exact `/param` path, issue
#219) AFTER the profile step - so `params` win over whatever profile `models` resolved
(or the inherited run profile when `models` names none). Being session overrides, they
persist with the sub-agent's session and survive its own `/model` switches.

**The foreground job is exempt from its one-off close (issue #633 follow-up).** A
foreground job (the run's main job, or one switched/added to the foreground) has a nil
launch, so `closes_on_done?` is true - but its round's `:done` ends its TURN, not the JOB:
it is the run's live, drivable agent and must stay in `/jobs`' live roster for the next
prompt. `JobRegistry#record` checks `foreground?` before `finish`, so the foreground job
is never finished by its own `:done`; only an explicit close ends it. Without that check
main was dropped from the live roster the instant its turn ended, because `retain` and
`/jobs` both read `finished?`. The `:running` the ended turn leaves is repaired back to
`:pending` by the idle worker tick / the loop's idle branch.

**deliver is NOT close - they are separate, and conflating them dropped an answer.** A
round's answer reaches the requester via `Job#finish`'s delivery (`requested_by&.deliver`).
If a stays-open job simply skipped `finish`, its first answer would be silently lost. So
the two are split: `Job#deliver_to_requester(value)` hands the value back WITHOUT closing;
`JobRegistry#record` uses it for a stays-open job's `:task`/`:relay` `:done`, and uses
`Job#finish` (deliver + close) for a one-off. The relay path also had to carry the reply:
`SessionManager#send_session` returns its content, `run_peer_messages` returns it, so the
relay round's `:done` result is the child's answer and `record` routes it back to the peer
it is answering (a foreground relay has no requester, so it is a no-op there).

Lifetime is EXPLICIT-CLOSE-ONLY (owner, 2026-12): a conversable job stays open until an
explicit close (`agent.close`) or the run ends - no idle timeout. A forgotten peer
lives to end of run; that is the accepted cost, and it is why the launch capability, not a
status guess, is the durable basis.

**`agent.close` closes on the MAIN thread, not the caller's worker.** A tool call runs on
the job's own `Worker` thread, but closing a peer is two main-thread-only acts: `Job#finish`
runs `JobRegistry#retain` (mutates the flat `@jobs` list) and `Job#retire` ends ANOTHER job's
worker thread (`doc/worker_design.md`: retire is main-thread-only). So `AgentCloseTool` does
NOT finish the peer inline - it pushes a `:close` control event onto the ONE registry inbox,
and the main drain (`JobRegistry#record`) answers it by `target.finish(nil)` (close + hand
the requester the nil close) then `target.retire` (stop the worker at once, release its
harness). Retiring rather than only finishing is deliberate: a finished-but-live peer would
be RE-OPENED by a later `agent.send` (`Job#reopen` revives a finished job whose worker is
alive), so the tool's promise "you can no longer send to it" would be false. `:close` is in
`Job::CONTROL_TYPES` and `Worker::CONTROL_EVENTS`, so it is never buffered or rendered.


## Thread ownership: the shared job list and the delivery counter (Step B, 2026-12)

The registry's `@jobs` list is the one piece of state BOTH the main drain and a
job's worker thread touch, so it was a real race (the owner flagged threading
violations as mandatory to fix). The main drain reads `@jobs` on every event
(`#job(id)`, `#retain`, `any_job_has_session_state?`, `#to_s`). It is written by
the main thread (`add_job`/`retain`/`remove_job`/`foreground=`) AND, once a tool
can start a peer, by a job's worker thread: `agent.spawn`/`agent.explore` reach
`JobRegistry#spawn_job`, and the run builder it calls does `add_job` - a write to
`@jobs` and `@next_id` from that worker thread, mid-drain.

Chosen: **copy-on-write under a `@jobs_lock` writer mutex.** The writers
(`add_job`/`retain`/`remove_job`/`foreground=`) hold `@jobs_lock` and REPLACE
`@jobs` with a NEW array (`@jobs = @jobs + [job]`, `@jobs - dropped`) instead of
mutating in place; `@next_id` is assigned under the same lock so two concurrent
adds never take one id. Readers take the current `@jobs` reference and iterate
that STABLE snapshot, so no read needs a lock and no reader ever sees a
half-applied mutation. The lock is writers-only: it is never held across a
reader, and a writer cannot block a drain that already captured the array.
`#retain` retires the dropped jobs OUTSIDE the lock - `Worker#stop` ends another
thread and re-reads the job list (`answer_owed_requests`), and neither belongs
under the writer lock (reentry).

The per-job `@peer_deliveries` counter is the second cross-thread count: it is
`+=` on the SENDER's thread (`Job#deliver`), `-=` on THIS job's worker thread
(`take_held_notes`/`take_peer_messages`), and read by the main thread
(`#pending_peer_deliveries`, which `#retain`/`live_peer?` call). A plain `+=`
across those threads can lose an update, so every read and write of the count
takes the job's own `@deliveries_lock`. Only the counter is wrapped: the queue
`post` is already a thread-safe `Thread::Queue`, and the staged-window steps
(`admit_arrived`/`snapshot`/`drop_staged`) stay on the worker's own thread, where
`EventQueue#claim_worker_step` already enforces single-thread ownership.

### The two scalars left unguarded, knowingly (#615)

The locks above came where the OPERATION on shared state is compound: `@jobs`
is a replace plus an id assignment a reader could catch half-applied, and
`@peer_deliveries` is a `+=` read-modify-write that can lose an update. Two
`Job` scalars of the same cross-thread class were left out ON PURPOSE, and
#615 is the explicit decision to keep them out:

- `@status` - written from both sides (the worker claims with `mark_running`
  and `reopen`; the drain finishes and repairs with `finish` and
  `restore_status`), read by both (`retain`'s `finished?`, the status line,
  `to_s`).
- `@awaiting` / `@awaiting_kind` - set and cleared around a request (the
  worker's `mark_awaiting`; `respond`'s clear can run on the drain once the
  worker is gone), read by the drain (`live_peer?`'s `awaiting?`, the status
  line's action-needed marker).

Under MRI's GVL a single instance-variable read or write is atomic - no torn
value - so the only failure a reader can observe is ORDER: a transition
interleaving with a drain decision. Every consequence is a one-frame effect
that self-corrects on the next tick or event - a status line a frame stale, a
`retain` that misses a just-finished job by one beat, a `live_peer?` that
flickers. The `@awaiting` pair can be seen split (the new flag with the old
kind): the same one-frame flicker, never a wrong run state. No consumer
depends on either scalar being current at an instant; every one re-reads.

The line drawn: a single ivar access stays lock-free and documented; a
compound operation, or a pair that must move together, gets a lock the way
`@jobs` and `@peer_deliveries` did. This is an MRI claim - a non-GVL backend
(where an access could in principle reorder) would revisit it. Recorded so the
next reader knows the scalars were considered, not overlooked.


## Event channel: fan-in to the ONE registry inbox (owner, 2026-11-14)

Jobs have an inbox (registry -> job) but no sender-side queue of their own - there is
no staged "outbox" to keep coherent with a second store, a job pushes straight in.
Every job pushes its events onto the registry's ONE inbox, and each event carries the
job id. The registry is the only reader of that inbox and the only place that turns an
event into a record entry in the job's buffer. ("Outbox" in `doc/worker_design.md` is
the WORKER's word for this queue - the worker does not own it.)

Why fan-in rather than one queue per job: the single-queue rule in `doc/worker_design.md`
is what guarantees total ordering. One queue means the order of events across jobs is the
order they were pushed - defined. With one queue per job there is no shared clock, so
cross-job order is undefined, and the registry would need a select/poll or a sleep/wake
pipe to learn which queue has data. Fan-in keeps the invariant with no extra mechanism.

`MainLoop#next_shown_event` (issue #286, increment 1) is the queue's reader: it pulls
every event and records each into its own job's buffer, so cross-job order is the push
order and no job's event is ever dropped. Which events are RENDERED is the loop's
decision, not a runner's: only the SHOWN job's events reach the console, and a
background job's output is read through `/jobs` rather than interleaved with a live
turn. `Worker#poll` is the raw queue read with no filter - a worker is a job's runner, not
the queue's reader. A foreign `:done` is recorded and its result delivered by the
registry; it does not end the loop, because the shown job's turn is still running.

The loop is `MainLoop` (was `Poller`): polling is one step of it, and it owns console,
stdin, the spinner and the registry it polls.

## Gates for increment 1 (the first runtime) - RESOLVED

Three things had to be settled before any runtime was built because they change existing
code. All three are settled; the wiring is what remains.

- **Main turn is job #0** (owner answered, 2026-11-14; open decision 4 closed). The
  registry has no special case, `JobRegistry#add_job` assigns ids in add order so the
  first job added is #0, and its buffer is just job #0's buffer.
- A host stops RUNNING a turn and AWAITS one: the registry is the executor. Decision
  resolved; increment 3 made the run's `MainLoop#run_turn` the awaiter and deleted
  `TaskRunner`. The host's registry is never nil: every reporting host (Command,
  CommandHandler) is built by the run with its registry.
- **A denied background dialog returns a real answer value** (resolved).
  `DialogTool#execute` blocks on `task.request(:dialog, ...)`, so the denial must come
  back as a value the tool can return to the model - a bare refusal is not an answer it
  can act on, not silence. `DialogTool` itself gets no denial path until a run wires in
  the registry.

## What the model does NOT collapse

These are orthogonal - the graph does not fix them:

- **FileList shared mutable state** (#300): a task graph LICENSES concurrent file
  reads and writes, which makes #300 mandatory. Today the harness dodges it by
  being sequential.
- **KV cache** (#238, one local slot): applies only to jobs with an LLM round. A
  command job pays nothing. Sub-agent batching (shared system-prompt + tool
  prefix, only the first re-reads) stays a #286-only mitigation, measured via
  RESP log lines tagged per job id (#248).
- **Consent / denylist** (#221, #389): applies to command jobs directly, to
  sub-agents only if they ever get `run.command`.

## Open decisions

1. **The commit point** (carried from increment 5, owner leans (b)): the stream's
   own final event, so a long turn can put a finished answer in the record while
   its spinner cell stays live. This is what gives `OutputBuffer#commit` its first
   production caller. Do not wire a consumer that assumes it.
2. **Which tails a save writes** once several jobs are retained: the foreground
   job's tail, the newest N entries across all retained jobs, or one saved block
   per job. `resume: replay_entries` is one window over one tail today. The
   foreground identity is already persisted; the record rule is not.
3. **Concurrency cap** for parallel command jobs: a fixed number or adaptive to
   CPU/RAM, and how it is measured. The graph permits concurrency; the cap is a
   scheduler knob on top of it.
4. **Is the main turn a job** (job #0 in the list) or a privileged foreground job.
   This decides whether the registry has a special case at all.
5. **Sub-agent consent posture**: inherit the main job's, or carry their own.
   Read-only sub-agents need none initially.

## Kinds

All four are JOB KINDS on one list, not four features: main-turn (foreground),
sub-agent (#286), command (#414), timed/delayed (#181). A timed job's dependency
is a clock predicate, not another job, so dependencies must accept non-job
preconditions: completion-of-a-job, a timer, or user input. A plain job-to-job
DAG is not enough.

## Phasing (bottom-up - no runtime before a feature)

- **Phase 0** (this doc + `analysis/286/`): harden the manager pattern with the
  cheapest job kind first - a background command (#414, no LLM round, no cache,
  no own session) - to settle outbox polling, dialog detection, inbox routing,
  foreground marking and the cap with the easiest probe. Then re-test with a
  trivial one-tool sub-agent and MEASURE the cache cost.
- **Phase 1** (`agent.explore`, #286): read-only sub-agent kind. Own session,
  restricted read-only registry, bounded iterations, returns SHORT FINDINGS rather
  than file contents. Built (Step A): `SubAgent` + `Tools::AgentExploreTool`, the
  `sub_agent` read-only manifest (at this phase `agent.*` was kept off peers, so no nesting), and the
  handle-not-wait tool semantics.
- **Phase 2** (#414): command jobs, real parallel execution under the cap,
  handle/poll API, consent dialog through the registry before start.
- **Phase 3** (#181): timed kind plus clock preconditions.
- **Deferred**: write-capable sub-agents; sub-agents with a different system
  prompt.
