# Unified loop: the poll loop as the harness main loop

Target design for the task/job/registry division of work (issue #286). Verified
against the Poller (now MainLoop) extraction baseline `3739f17` (2026-11). Cross-refs:
#286, #36/#198 (steering notes), #221 (the /yolo gesture hack), #267 (its tech
debt, #424. Read `doc/task_model_design.md` and `doc/worker_design.md` first.

---

## The idea (owner, 2026-11)

The polling loop IS the harness main loop. There is no "enter running task"
step and no separate execution path: starting a turn is just "send a
note/prompt event to the foreground job." One loop, two *modes* of that loop:

- **Spinner mode** - the foreground job's worker thread is live; the loop
  renders the spinner and drains the event queue. This is what runs when you
  "start typing" is false.
- **Edit mode** - the user starts typing; the loop enters the edit state and a
  submit is read. From edit mode, **all commands are allowed** - the full
  CommandHandler registry, idle or mid-turn alike.

So "prompt" and "steering note" are the SAME submit reaching the foreground
job; the only difference is whether a worker thread happened to be alive
(prompt starts one, note lands beside one). The `InputPath` is already this one
shared read (`cli.rb` wires one `InputPath` both the idle read and a note read
use). The unification is to stop routing a mid-turn submit through the
special-cased note plumbing and route it through the one command handler instead.

## Why (the hack this removed)

Before the mid-turn dispatch landed, a mid-turn submit was a "note," and the
ONLY command it could honour was a hardcoded `MainLoop#commit_note` gesture:

```ruby
if (toggle = self.class.yolo_note_action(note))   # ugly, not scalable (#221/#267)
```

Every other command the user might want "at any time" (`/stream`, `/model`,
`/compact`, ...) is swallowed as plain steering text. A single loop whose edit
mode submits to the one CommandHandler makes the gesture-dispatch hack
unnecessary: a bare word is a note-event, a `/x` is a command, both in one path.

## Shipped: mid-turn dispatch (state-only inline)

The first routing step is in. A submitted block in the poll loop
(`MainLoop#read_pending_note?`) and the idle submit both go through ONE
dispatcher, `CommandHandler#dispatch(text, live:)` (issue #661), so they can
never disagree on what a line is - a `!` classified as a bang on one path and
free text on the other was issue #647. `dispatch` reads the shared `InputKind`
(`lib/input_kind.rb`) once and either CONSUMES the line or hands it back:

- a `"/"`-prefixed submit goes to `dispatch_slash`, the run's `CommandHandler`
  registry on the MAIN thread. The handler is a loop-level collaborator, NOT on
  the TurnEngine - the model layer must not own the CLI dispatcher.
- a `"!"`-prefixed submit runs the shell command on the MAIN thread
  (`CommandHandler#run_bang_command`), exactly as at the idle prompt: the worker
  is on its own thread and the bang path never touches the model or the queue,
  so it is safe while a turn is live and must never fall through to a note.
- a bare line is NOT owned: `dispatch` returns `:text` so the CALLER decides -
  an idle `#handle` records it and submits a turn; a live `#read_pending_note?`
  commits it as a steering note (`route_input` + `commit_note`, byte for byte).
  Only the caller knows whether a turn is live, so the note owner stays in the
  loop, not the dispatcher.

`dispatch_slash` runs a `"/command"` INLINE on the main thread (the poll loop IS
the main thread), gated by `Command.mid_turn_safe?` when `live` is true:

- **default true** (edit mode allows all commands); a command opts OUT when it
  cannot run safely while a turn is live. The hazard is `#run_on_task` - driving
  an LLM round would start a SECOND drain loop over the single queue (double
  render, lost events) - so `/retry` and `/compact` opt out and are refused with
  a hint. `/exit` opts out: it quits the run, with no live loop to act in. The
  posture toggles (`/yolo`, `/stream`, `/plan`) are pure
  TurnEngine state writes and stay safe.

This is what deleted `MainLoop#yolo_note_action` and the `commit_note` gesture
branch: `/yolo` mid-turn is now just `dispatch('/yolo', live: true)`.

## Command routing in the unified loop

A submit from edit mode is classified once:

- **bare text** -> a note/input event to the foreground job (`route_input`,
  the override rule from `doc/task_model_design.md` preserved exactly).
- **`/command`** -> the shared `CommandHandler` registry, on the MAIN thread
  (commands always run inline; only *prompts/notes* touch the job queue).
- **`! command`** -> the bang path on the MAIN thread (`run_bang_command`): the
  shell runner, never the model and never the job queue (issue #647).

A `/command` that mutates the *running turn* must reach the foreground job as
an event rather than mutate shared state from the loop (the "more event-based
logic for various commands" the owner wants):

| command  | unified-loop behavior                                   |
|----------|---------------------------------------------------------|
| /yolo    | posture write on TurnEngine (main thread), no task event   |
| /model   | event to the foreground job: "change model" for its turn|
| /compact | event to the foreground job to compact (improvement on  |
|          | the current main-thread implementation)                 |
| /retry   | push event to the task, or restart its thread, per the  |
|          | task-thread lifecycle chosen below                      |

(The `/resume` slash command has since been REMOVED: resuming a saved session is
a startup option only - `--resume <id>`.)

## Worker-thread lifecycle (both open, undecided)

The worker stays a **separate thread** (owner). Two workable lifecycles, both
acceptable; pick when the first slice needs an answer:

- **Start/stop on demand** (current model): a submit that finds no live worker
  starts the thread; `:done` ends it. Smallest change to `TaskRunner`.
- **Always-running worker**: one foreground worker parked on its inbox, woken by
  each input event; the loop never starts/stops it. Cleaner "one loop" story,
  bigger change to Worker/Job.

ANSWERED (owner, 2026-11-27, step 4 below): the always-running worker. The
section is kept as the record of what was weighed.

## What already exists (so this is unification, not a new subsystem)

- One `InputPath` shared by idle prompt and mid-turn note (`lib/input_path.rb`).
- `MainLoop` owns the drain loop + spinner + note path (this commit), so the
  loop's mid-turn logic is already in one class to edit.

## SHIPPED: the loop reads the queue for every job (increment 1)

`MainLoop` (renamed from `Poller` - polling is one step of the loop, not its
identity) now owns the registry it polls and reads the ONE queue for EVERY job:
`#next_shown_event` records each event into its own job's buffer and keeps pulling
until an event for the SHOWN job arrives. Only the shown job's events are rendered;
a background job's output is read through `/jobs` rather than interleaved with a live
turn (owner decision). A foreign `:done` is recorded and its result delivered but does
not end the loop. `Worker#poll` lost its job-id filter: a worker is a job's runner, not the
queue's reader.

This is the prerequisite for the rest of the plan: a loop that filters the queue by one
job id can never BE the run loop, and a parked worker alone buys nothing while a
per-turn loop is still built for each turn.

## Suggested increments (small, each shippable)

1. Add a mode/state to the poll loop (spinner vs edit) without changing routing
   yet - the shared `InputPath#edit_state?` is the seed.
2. SHIPPED (state-only inline). Route a mid-turn `/command` submit to the shared
   `CommandHandler` (now `CommandHandler#dispatch(text, live:)` after #661, then
   `#dispatch_slash` + `Command.mid_turn_safe?`). State-only commands run inline;
   a model/rebuild command is refused (see "Shipped" above).
3. SHIPPED. Deleted `MainLoop#yolo_note_action` + the `commit_note` gesture
   branch; `/yolo` is an ordinary command through the handler.

## Remaining increments (owner order, 2026-11-24)

The lifecycle question is ANSWERED: an ALWAYS-RUNNING worker parked on its job
inbox, not a thread started per turn. `MainLoop` is to REPLACE `CLI#run` - a run
must not have two mains. Order:

2. SHIPPED (mechanism). A worker parks on its own `@await_work` queue (NOT the job
   inbox - the drain loop is the inbox's reader, so a steering note stays there);
   `Job#deliver` routes a delivery to the live worker's `@await_work` (via
   `job.worker`), else to the inbox. `JobRegistry#await_turn` delivers a WORK item
   and awaits its `:done`; `worker_for` parks a worker.
3. SHIPPED (the run loop). ONE `MainLoop` for the whole run: `CLI#run` builds the
   shared `InputPath` + the foreground job's parked worker and runs the loop; the
   idle prompt read (`read_prompt`, modeline from CLI) and a turn's drain
   (`run_turn`: submit WORK, drain to the shown job's `:done`) are two modes of it.
   Deleted: `Task.run`, `JobRegistry#run`/`#await_turn`, `PromptReader` (folded
   into `read_prompt` + `CLI#render_modeline`), `TaskRunner` (the mixin survives as
   `Reporting` - console roles only; `Command#run_on_worker` is the wrapper and
   `MainLoop#run_turn` reports a worker error via `CommandHandler#report_turn_error`).
   Spinner storage moved onto the loop.
4. Live `/compact` and `/retry` as control events drained beside the note in
   `TurnRunner`; their `mid_turn_safe? = false` refusals deleted. `/jobs add` last
   (it builds an agent).
5. Interrupt and shutdown semantics for a parked worker.

4a. SHIPPED (the request event, `/compact` half). A mid-turn command that wants
   work on the live turn sends a `RequestEvent` (`lib/request_event.rb`): the
   loop pushes it straight onto the worker's own `@await_work` (the channel WORK
   and STOP already use - the Thread::Queue is the synchronization; no mailbox
   flag, no mutex) and the worker services it as a mini-turn INSIDE the live
   turn, before that turn's `:done`. A mini-turn pushes NO `:done` of its own:
   the `:done` finishes the JOB (`Job#finish` is once-only), so a mini-turn
   `:done` would finish the job mid-turn and drop the real turn result. Live-
   ness lives on the JOB: `Worker#run_round` marks the job running, and
   `Command#turn_live?` reads `main_loop.shown_job.running?` - the loop holds no
   live-ness flag. `/retry` is NOT yet converted; `/jobs add` last.

4b. SHIPPED (the loop holds no worker). `MainLoop` had a `@worker` ivar -
   duplicate state: a worker belongs to its JOB (`job.worker`), and the loop
   shows the FOREGROUND job, so the worker it acts on is always
   `shown_job.worker` (built lazily on first use; `CLI#run` builds none). A
   `/jobs` foreground switch repoints only `registry.foreground` - it NEVER
   stops a worker; every job keeps its own parked worker alive (`repoint_worker`
   deleted). An interrupt stops the shown job's worker and the next `#worker`
   call REVIVES the same worker (a `#stop` keeps the stopped worker on the job; a
   STOP left in the queue belongs to the thread that died for it).

## 4d. Open decision (owner, 2026-11-25): what crosses the thread boundary

GOAL restated: async execution of jobs; NO modal blocking call from main; main
is constantly running an event loop. Two candidate models:

- **A - events only.** Each job's worker dispatches incoming EVENTS itself (a
  kind -> action table: prompt / compact / retry / note / stop) and answers
  with events. No block of executable code ever crosses the boundary. Inside
  the worker, the LLM loop checks incoming events between calls; reactivity
  INSIDE one long call would need a dedicated thread per LLM call (later).
- **B - task queue.** Each job's worker pops WORK items (blocks) from its own
  queue. Posting is 100% async to the caller - the caller never waits. A task
  that must not interleave (idle /compact, /retry) is posted only when the
  queue is idle. Steering notes reach a long LLM iteration at the request
  boundary (the mailbox drain), not by preempting a call.

Where the code already stands (measured against `refactor/286-unified-loop`):

- The worker IS a per-job parked thread popping its own `@await_work` queue -
  B's mechanism already ships (increment 2/2a).
- Steering notes are already event-only: `route_input` -> job inbox -> drained
  at the request boundary; a worker never receives a note "block".
- `/compact` mid-turn REVERTED to refused (mid_turn_safe? = false): the
  deferred `RequestEvent` made `/compact` announce "applied at the model's
  next request" and then possibly never run. It is a request of its own - it
  submits a :compact round and the loop drains it (issue #286). The request-event
  MECHANISM still ships and is still exercised in main_loop_spec; `/retry` is
  still refused mid-turn.
- The ONLY block crossing the boundary today is the worker's queue item
  (`Task::WORK` in the naming of the time)
  (`submit_work { commands.run_prompt(t, text) }`): a closure capturing main-
  thread state (the text, the handler). This is what an A-model must replace -
  with what? The text is data, but "run the prompt pipeline" is behaviour the
  worker would need its own table for (it already has one for `:compact`).
- Increment 4c removed the modal `run_turn`/`run_on_worker`: a submit posts the
  item and the SAME loop drains to `:done`. The remaining block on main is the
  drain's own poll timeout (bounded, not a wait-on-task).

DECIDED (owner, 2026-11-25): **B is the baseline**, and a queue item is
**metadata + task block** - `{ kind:, job:, block: }`. Nothing can be reasoned
about a bare Ruby block, so the KIND is what makes the queue controllable
(ordering, idle-only posting, refusal). The per-case shoveling that exists
today is a failure, not the design: the bespoke `RequestEvent` envelope for
`/compact` becomes a normal queued item `{ kind: :compact, block: }` on the
same queue, and the worker dispatches by kind instead of special-casing
`RequestEvent.deliver?`. Steering notes are NOT an "event approach" either -
a private channel per case is asynchronous spaghetti; the note path is to be
re-expressed as `{ kind: :note }` through the same queue (fold-at-request-
boundary semantics unchanged, increment 4e). The dialog request/reply axis
(stdin answers) is a different axis and stays as-is for now.

So 4d = item metadata + kind dispatch + the compact conversion + the
Interrupt-in-turn fix (a raise must always end with `:error_ctrl` + `:done`
so JOB status remains the single liveness source and a drain can never hang).

Do NOT park a worker before the loop owns the queue: a parked loop and a
per-turn loop reading the same queue steal each other's events (measured - the
suite hangs). Increment 3 removed the per-turn loop, so one reader remains.

## Step 4 (owner design, 2026-11-27): the worker is ALWAYS RUNNING, not parked

The increment-2/2a "parked worker" is REPLACED. A worker thread runs for its job's
whole life: `#start` spawns it once and its loop pops its own `EventQueue` forever;
an IDLE worker is a thread pending in that pop. `:stop` unwinds a live round and the
loop CONTINUES; `:shutdown` is the only event that ends the thread. There is no park
state, no `parked?`, no revive and no kill-and-respawn - the park had no safe point
(the flag said "parked" before the pop that was supposed to hold the thread there,
so a revival resurrected a worker still inside its old turn's `ensure`), and a thread
blocked in a pop costs nothing worth saving at 1-5 threads per run.

A job a live worker drives is never `:finished`: `Job#mark_running` re-opens it, so a
turn's `:done` ends the TURN and `Job#finish`'s retain rule only ever drops a job
nobody is driving. `MainLoop#worker` builds the worker on first use and never
replaces it.

## A submitted turn is drained by reading the JOB, not handle's return value

`MainLoop#run` decides whether to drain by asking the registry's shown job
(`shown_job&.running?`), not by looking at what `CommandHandler#handle` returned.
A command that submits a turn (an idle `/compact` or `/retry`) posts its round and
returns `nil` - live-ness is the JOB's status, never a return value - so keying the
drain on the return value sent the loop straight back to the prompt with the round
running and nobody reading its events: the round ran on the worker and rendered
nothing, spinner included. `MainLoop#begin_turn` therefore marks the job running
when it posts the round, so the loop can read the state back without racing the
worker for it. The lesson this cost: a probe that drives `drain_tick` directly
passes on broken code because it bypasses the very decision that was wrong - only a
probe through `MainLoop#run` reproduced it.

## Spinner visibility is the JOB's state (owner rule, 2026-12)

The spinner is visible while the SHOWN JOB is working - a job whose worker is in a
round - and never because of what an event queue happens to hold. The first version
gated the frame on an empty registry inbox, which failed twice: a submitted
`/compact` or `/retry` spends its whole wait with its own round still queued, so it
got no spinner; and a BACKGROUND job's events fill that inbox constantly, so an idle
shown job got a spinner flashing on and off. `UI::StatusLine#show_spinner_if_waiting`
reads the SHOWN JOB and nothing else - but `running?` alone is not enough: a resumed
job carries its SAVED status and can come back `:running` with no worker, so the
rule is `MainLoop#turn_busy?` (status AND a worker the job owns). A job the factory
builds has its worker from the moment it gets a harness (`TurnEngineFactory#attach`),
so `MainLoop#worker`'s lazy `worker_for` is the fallback for a job built outside the
factory, not the normal path. The status line gives up its row AT THE PRINT
(`MainLoop#print_line`), never per drained event: a `:spinner_detail` is the wait's
live view and must not erase the line it is drawing, and nothing the loop prints may
share that line with the frame (issue #614). See `doc/worker_design.md`.
**The :running claim is OWNED by the round that takes it (issue #823).**
`turn_busy?` gating saved the spinner, but a job left claiming :running with no
live worker round still made every tick take the live input path (a prompt read
as a phantom note) and froze the idle line at "N background job(s) working".
The e63caae8 fix patched this with two pollers - `MainLoop#repair_stale_turn_flag`
(the shown job, every tick) and `Worker#repair_stale_status` (any job, whenever
the worker idled) - that dropped a claim nobody drove back to :pending. #823
deletes both: the round that placed the claim with `mark_running` releases it in
`run_round`'s ensure BEFORE it pushes `:done`, so a reader that sees a round's
end never sees its claim standing; `Worker#stop` releases the claim of a thread
it killed mid-round (that ensure never ran). Nothing re-opens: `reopen` belongs
to `mark_running` alone, so a finished job stays finished - the first repair
version re-opened one, resurrecting a finished one-off sub_agent to :pending on
its next idle tick (the owner's "finished but pending" report) and making it
untrimmable by the retention cap.

## One tick, always spinner mode (owner rule, 2026-12)

`MainLoop#run` is a loop over ONE tick (`#run_tick`): drain what is available, take
input, draw the status line. There is no idle branch and no drain branch - draining
is what the tick does while the shown job is live, and reading is what it does when
the user has typed. `read_prompt` (the modal idle read) is DELETED; the idle submit
goes through `#idle_read_eof?` -> `#dispatch_idle_read` -> `CommandHandler#handle`.

**The run is always in spinner mode.** Every tick draws one status line, an idle
foreground included. While the shown job is in a round the line is that turn's own
spinner (animation glyph, elapsed clock, `turn_badge`). While it idles the line IS
the prompt line: `UI::StatusLine#modeline_text` drawn as a bare frame - fixed glyph, no
elapsed clock, no badge (the modeline text already carries the job and posture tags,
so a badge would print them twice) and no "..." decoration. The idle line is
therefore the same text the user then types into, and it can never drift from it.

**The modeline lives in `UI::StatusLine`** (`#modeline_text`, built with the same
`mode_badge`/`job_tag` builders the spinner badge uses). CLI no longer owns it and no
longer passes a `modeline:` callable. The text is RETURNED, never printed by the
builder: the loop draws it as a frame, and prints it only when the editor takes the
line over. A line drawn IN PLACE must be erased before the read that replaces it -
skipping that left the idle frame and the prompt on one row.

**The idle read is PEEK-GATED only where the peek is trustworthy.** `#idle_read_peek_gated?`
answers true when stdin answers `input_pending?` (a raw-held tty, a pty, a test double)
or when the loop holds stdin raw. Elsewhere the idle read stays modal, and that is a
MEASURED decision, not a shortcut: on a cooked Windows console (the owner's box, where
`raw!` is refused because Ctrl+C must stay a signal) `input_pending?` is `false` with
nothing typed and stays false until a whole line has arrived, so a peek-only idle read
would tick forever and never prompt. Measured with `tmp/scratch/286/peek_feasibility_probe.rb`
under `bundle exec` on that console:

```
input_pending? with nothing typed: false
gets read: "test\n"
```

On a raw-held host the tick never blocks on stdin, which is what lets a BACKGROUND
job's `:__request__` (a dialog) be serviced while the user is not typing - the modal
read could not, because it blocked the only thread that drains.

**Interrupt semantics moved with the read.** The tick never blocks, so a SIGINT lands
either on the worker thread (the worker's own rescue ends the turn with `:error_ctrl`
+ `:done`) or on the main thread inside a tick. `#run` therefore has ONE Interrupt
rescue: a BUSY worker gets a TURN abort and the loop KEEPS LOOPING (the abort is
written on the turn's error slot so the next tick's drain reports it), and only an
interrupt with nothing busy is the quit gesture that re-raises so history and the
session save. Re-raising for a busy turn used to end the whole run: the turn was
aborted but the loop never saw it.

## One note read per live tick, and requests answered where the waiter blocks

A live tick reads stdin ONCE, through `#read_pending_note?`. `#drain_tick` used to
poll stdin on every drain step: on a peek-trustworthy host a whole line can sit
unread while the loop drains, and each drain step re-read that SAME line, so the
EOF of a Ctrl+D was never seen and the loop hot-spun (measured: 147 ticks and 292
reads in 20s with the job still live). A note read that hits Ctrl+D aborts the TURN
on the tick that saw it and the run keeps looping - the old `throw(:turn_aborted)`
was caught by the NEXT drain tick's own `catch`, which read the swallowed EOF as
"stdin ended" and exited the run.

A request is answered on the CHANNEL its requester waits on. `Worker#request` blocks
on the worker's own reply queue, so `MainLoop#handle_request` answers the job's LIVE
worker (`#answer_request`); `Job#respond` makes the same choice for every other
caller. Answering through the job INBOX instead left the worker blocked forever: the
spinner froze on the answered dialog and the round never resumed.

Verified against `refactor/286-unified-loop` at the commit that removed `read_prompt`
(2026-12): `spec/lib/main_loop_spec.rb` "MainLoop#run is one tick in always-spinner
mode" pins the four rules (no read while nothing is pending; the modal fallback still
reads; the idle frame carries no glyph animation, no clock and no "..."; the idle
frame reports the background jobs).

## One queue per job, one reader, and no kind is special (owner rules, 2026-12)

`Job#event_queue` is the job's ONE incoming queue and the worker shares it. The
worker thread is the queue's only reader: admit, peek, dispatch, discard and the
staged window belong to it, and `EventQueue` ENFORCES it - the first admit names
the owning thread and a staged step from any other thread raises. The main thread
may only `post`, plus the probes (`inbox_empty?`, `staged_size`, `pending_kinds`).
A force-stop is the one hand-over: `Worker#stop` releases the claim once the
worker's thread is gone, so a reader that outlives it (`Job#take_value`, a rebuilt
worker) claims the window instead of raising at a thread that can never stage.

The queue has no note rule and ONE taxonomy. `QueuedEvent::SHAPES` is the kind
table (each kind and the shape it must carry); the worker's action comes from
its OWN state, not from a queue rule. A `:submit` is a TURN when the worker is
idle - `Worker#dispatch` runs it through `SessionManager#run_prompt` and keeps
draining the staged submits in arrival order (`EventQueue#take_next_staged`) so
a queue filled while the worker idled becomes that many turns. The SAME kind is
HELD steering when one of this worker's rounds is live: `dispatch` parks it and
the live turn's request boundary (`TurnRunner` -> `SessionManager#take_held_notes`
-> `Job#take_held_notes`) claims it. `:compact`/`:retry` run as mini-turns,
`:stop`/`:shutdown` are control, `:deliver` is HELD for `Job#take_value`. A held
value is never executed, never re-posted and never removed by the dispatcher.
`Job#take_value` admits arrivals until one carries a value and moves past a round
or control event rather than handing it back. A second grouping over the same
kinds (a "payload kinds" list that then had to be split again) is the dual logic
this removed: what a worker RUNS and what it HOLDS, read from its own state, is
the only distinction the code acts on.

Measured hazard: polling `Thread::Queue#empty?` from the main thread while a worker
is parked in `pop(false, timeout:)` kept that pop from ever returning - the note
sat in the inbox and the worker never admitted it (a worker parked in the timed pop
has an EMPTY `Thread#backtrace`, which is how this was found). A wait for "the
worker has taken it" must poll the staged window (`staged_size`), not the inbox.
## The drain is not gated on foreground liveness (owner rule, 2026-12)

A second prompt sometimes never ran: `drain_finished?` peeked the registry
inbox for a shown-job `:done` and refused to drain while the peek was empty,
so a background job's events - and the foreground work queued behind them -
stalled on whether the user happened to be watching. The rule now: every tick
takes the next event of the registry inbox whatever job it came from
(`MainLoop#next_event`), and `JobRegistry#record` is what a `:done` finishes
ITS OWN job. `drain_tick` answers only whether the event it read was a SHOWN
job's `:done` (that ends the turn); a background `:done` ends nothing in the
loop but is still recorded. The old `drain_finished?` was deleted: its
`!job.running?` tail could never fire, because at every `:done` of a queued
chain the job is still `running?` (measured on three chained prompts).

Store and render are separate ownership: `store_and_render` stores EVERY event
into its own job's buffer (`JobRegistry#record`, which also keeps the buffer
window current) and `render_event` paints only the SHOWN job's event. A
background event is kept for the run record and drawn nowhere - the baseline
left such an event in no buffer at all, which is how a background job's turn
was silently lost.

The save heartbeat rides the same tick: `MainLoop::SaveBeat#beat` posts one
`:save` ask per job per `SAVE_HEARTBEAT_INTERVAL` so a job whose own safe
points are rare (parked between turns, waiting on a dependency) still
persists. The main thread only POSTS; each job's worker performs the write on
its own thread (`Worker#perform_save`). It asks ONLY a job with a harness AND A
LIVE WORKER: a job stopped out of the run has no reader for its queue, so an
ask to it is never consumed - the events pile up one per interval forever and
the log shows `save requested` with no `saved on request` after it (measured:
six beats, zero saves). A job the factory builds now HAS its worker the moment
it has a harness (`TurnEngineFactory#attach`), so a restored job is no longer in
that no-reader class. Jobs with no live worker are quiescent, and quiescent
jobs are exactly the ones `SystemSaver#save_run` writes itself at `/save` and
at exit, so nothing is left unsaved by the rule.

A FINISHED job is skipped by the beat (issue #665): a finished one-off keeps a
parked-but-alive worker until the retention trim retires it, so the liveness guard
alone never excludes it, and its chain is static - the beat re-saved the same bytes
every interval forever. It is not left to the exit save either: `Job#finish` takes
exactly ONE save of that chain, routed as `SystemSaver#save_run` routes a save
(issue #674): a worker with a ROUND running is asked (`:save` on its own queue - it
owns its chain), a parked or missing worker is written by the drain thread that runs
`finish`. The write is complete when `finish` returns, which is what the `agent.close`
path needs: `JobRegistry#record` finishes the peer and stops its worker in the SAME
step, so an ask posted there could die with the thread. The beat covered a case the
job's own save points do not: `maybe_auto_save` is gated on `settings.auto_save`
while `Worker#perform_save` is not, so with auto-save OFF a short one-off had no
mid-run writer at all and a hard kill before the exit save lost its chain. Only the
job's own chain file is written there - a per-job `finish` cannot assemble the
layered record, so `system.json` stays the run owner's (the exit save).

`:save` is a `QueuedEvent` kind of
shape `:none` and one of the worker's SERVICE_KINDS, so a `:save` staged
behind a live round is taken at that round's next safe point instead of
waiting behind the events queued before it. The mid-loop cadence
(`SessionSaver::SAVE_DURING_LOOP_INTERVAL`) and the boundary saves pass
`force: true` at points where a write is never redundant (a compaction that
just replaced the chain); the 0.5s de-dup interval used to skip those.

A safe point claims ONLY the kinds it can run. A shape-`:none` event carries no
block, so the sweep of a live round (`Worker#service_block_events`) peeks with
`control: false`: a `:stop` or `:shutdown` stays staged for `Worker#dispatch`,
which is the one place that applies the rule a signal carries. Consuming a
signal at a claim point that cannot run it was the defect (issue #716): the
sweep called `event.block.call` on the signal (crash), and the claim had already
removed it from the window, so `EventQueue#discard_up_to(:stop)` never ran and
the work the user had cancelled ran as a turn anyway.

That is also why the idle loop's claim of its staged window is a PEEK
(`EventQueue#peek_staged_signal`) taken BEFORE the queued submits: the signal
must still be in the window for the discard to see the work before it, and a
signal outranks arrival order for exactly that reason. The pop only ever sees
the inbox, so a signal the sweep left in the window is otherwise unreachable -
and a `Thread#raise` that lands between rounds (the abort's own raise often
arrives after the round it targeted had ended, because answering what a turn
owes ENDS a turn blocked in a request) must be absorbed by the loop: the thread
ends on `:shutdown` alone, and a job whose worker died has no reader for its
queue.

## SHIPPED: the dialog is the third mode (#740)

A dialog the loop serves is a MODE of the tick like the turn and the idle
line: the dialog queue is loop state (`MainLoop::DialogQueue` owns it, one
per loop) and its HEAD is the dialog being served (#778), the status line is
the dialog's own frame (fixed glyph,
the ask's title, the SHOWN job's tag, a count of the dialogs waiting behind
it), and each tick peeks for a keypress and then reads through the ONE input
path (`InputPath#read`). A `/command` or `!cmd` line typed in the mode runs
through `CommandHandler#dispatch` and the dialog stays open; bare text is the
answer; Ctrl+D cancels the dialog (never the run); `/dialog` re-prints the
header. The request/reply axis 4d left alone is untouched - the worker still
blocks in its reply queue, only the main thread's serving changed.

## SHIPPED: the action-needed marker (#753)

A dialog waiting on a person used to surface as small plain text - `[N want
input]` on the turn frame, a clause of the idle message - and the field report
was a sub-agent parked on an access-gate grant dialog while its parent's turn
looked perfectly normal. It is now a segment of its own, `Spinner#alert`, drawn
right after the frame glyph with a glyph of its OWN (`ALERT_FRAMES`, one step
per `ALERT_STRIDE` working frames), so the line reads as two spinners and the
one that needs an answer pulses beside the working one.

Three rules hold it together:

- **It outranks the message.** `SURVIVAL_PRIORITY` puts `:alert` directly under
  `:glyph`: a narrow terminal truncates the working text before the marker
  instead of losing it with the suffix. A person's answer is the one thing on
  this line that cannot be given up.
- **It keys on outstanding DIALOGS**, not on "any job awaiting". `Job#awaiting?`
  is deliberately broader - `Worker#request` raises it for every kind - so the
  kind rides along on `Job#mark_awaiting(value, kind:)` and
  `Job#awaiting_dialog?` answers the question; a request kind no human is part
  of cannot then make the marker cry wolf. The count is every job blocked on a
  dialog LESS the one being served: that one is on screen as the dialog frame,
  which carries no marker (the count of dialogs held BEHIND it stays on that
  frame's badge).
- **It replaces the plain count rather than adding to it**: `wants_input_badge`
  and the idle message's "N job(s) want input" clause are gone, so the number is
  stated once - in the palette's dialog-alert hue, loudly.

**The rule behind it (owner, after the field test): ONE dialog is on screen at a
time and everything else waits.** A background job's ask used to be held over a
live foreground turn as well as over an open dialog, which is how a sub-agent
ended up parked behind a turn that looked perfectly normal - the marker saw it,
but the user had no way to reach it, and `/dialog` printed a bare job tag. So
`handle_request` defers ONLY behind the dialog being served: a live turn is not
a reason to hold.

That leaves the marker pointing at a queue, so the queue got a route:

- a held ask is ANNOUNCED when it is held, naming the job and `/dialog`;
- the list names each held ask by job AND by title - a bare job tag does not say
  whether the user can answer it.

The queue is WALKED rather than numbered (#778): `/dialog next` (or `n`) sends
the dialog on screen to the BACK and the next one takes the head, `/dialog prev`
(or `p`) walks the other way, and the queue is a circle. A number was the first
answer to "which one", but it re-numbered the whole queue every time it was
used - after `/dialog 3` the numbers meant something different from what the
list had just printed, which is how the user got lost.

The marker stays in the SPINNER (owner rule): the status line is the only surface
a busy foreground cannot scroll away, so a hint printed by a command is worth
nothing next to it. Printed lines and the status line are different media - the
marker is the one that is guaranteed to be on screen.

**`/dialog` takes the line (#753's follow-up).** A dialog is drawn, not typed
into: on a host that can peek its stdin, `dialog_input_ready?` waits for a
keypress before `service_active_dialog` enters the editor, so the loop stays in
spinner mode and the foreground keeps printing while the user looks for the ask.
An explicit `/dialog` therefore asks for the read (`#request_dialog_read`),
which `dialog_input_ready?` honours once: the next tick enters the editor, the
console stops, and the dialog is the line the user types into. An AUTOMATIC
escalation does not ask - #639's non-blocking dialog stays as it was. ESC is
already the way out: an `InputPath::ROUND_TRIP` keeps the draft,
`service_active_dialog` carries it, and the ask is still there for the next
`/dialog`.

The request is the DIALOG's, not the loop's: it lives in the dialog's own
queue entry (`:read_now`) and is read through `#dialog_read_requested?`, so it
dies with the dialog it was made for - an answered or abandoned dialog never
leaves a read waiting for a later one. That tick also does NOT drain
(`run_tick`: `dialog_read_requested? ? false : drain_tick(...)`): draining first
printed the foreground's output BETWEEN the dialog's header and the editor's
prompt, pushing the ask - the one thing the user came to read - off the screen.
The dialog gets the line with nothing printed in front of it.

## Remaining work (issue #286)

- Mid-turn `/retry` conversion; `/jobs add` last (it builds an agent).
  (`/jobs` itself is now `mid_turn_safe?`: the list/switch/delete forms run
  mid-turn; only `add` refuses itself while a turn is live.)
- The idle line's peek gating is host-dependent by design; a raw-hold-capable host is
  where a background job's dialog can be answered while the user is not typing.

