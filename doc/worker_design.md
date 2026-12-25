# Worker: async round design

Design notes for `lib/worker.rb` (a job's async runner) and `lib/main_loop.rb`
(the run's main loop): how a round runs on a background thread while all console
I/O stays on the main thread.

---

## Single-thread I/O rule

The worker runs a round on a background thread and writes NOTHING to a stream.
Rendering, the spinner, the console and the note editor belong to the drain loop
(MainLoop), never to a worker: a worker holds its job, its registry, its event
queue, its harness and its turn clock, and nothing else. It pushes typed events
onto the SINGLE event queue (the outbox); the main thread's drain loop reads from
that queue, stores each output event into the OutputBuffer (structured log),
and renders to stdout in order. There is no second channel - one queue
guarantees total ordering.

## Single event queue

The outbox (`Thread::Queue`) is the ONLY worker-to-main channel - it is the WORKER's
name for the registry's ONE inbox (`JobRegistry#inbox`), which the worker does not own.
Both output
events (`:text`, `:spinner_detail`, ...) AND control events (`:done`,
`:error_ctrl`, `:__request__`) travel on it. The drain loop pops one message at
a time and dispatches by type. Total ordering of all visible output follows
because every event flows through exactly one FIFO.

Under the registry design (issue #286 phase 0, `doc/task_model_design.md`) the queue
belongs to the registry, not to one worker: every job pushes onto that ONE queue and each
event carries the job id. Fan-in keeps this guarantee across jobs - one queue per job
would leave cross-job order undefined.

The loop that reads it is `MainLoop` (renamed from `Poller`: polling is one step of
the loop, not its identity). The loop owns the registry it polls and records EVERY
job's event; it renders only the job it shows. A worker hands the loop nothing but its
own runner state - `Worker#poll` is the unfiltered queue read.

Protocol:

```
Worker thread -> Main thread: push_event(type:, origin:, content:) [outbox]
Worker thread -> Main thread: request(type, **payload)             [outbox, blocking]
Main thread -> Worker thread: worker.respond(value)                [reply channel]
Main thread (drain loop):   poll outbox, dispatch by type
```

## The always-running worker (issue #286 increments 2-4)

A worker runs for its JOB's whole life: `#start` spawns ONE thread per job, and that
thread loops over its own `EventQueue` - `:prompt` runs a turn (`run_round`),
`:note` on an idle worker REPORTS the note (no live turn can fold it),
`:compact`/`:retry` run as mini-turns inside a live turn,
`:relay` is the round an IDLE worker posts for itself to claim a held peer
delivery (see the claim-point section),
`:task` runs the work a started job was given and its `:done` carries the result,
`:stop` unwinds a live round and the loop CONTINUES, `:shutdown` ends the loop. An
IDLE worker is simply a thread pending in the pop: there is no park state, no revive
and no kill-and-respawn (the increment-2/3 "parked worker" was replaced by this in
step 4 - the park had no safe point, and a parked thread costs nothing worth saving).
A turn ends with a `:done` event; the THREAD ends only on `:shutdown`.
The `:done` carries the round's `round:` kind: `JobRegistry#record` finishes a job on a
plain `:done` (a `:task` round's value is the job's result) but a `:relay` round is exempt -
it owes no result, and closing the job on it would end a conversation that is still open.

ONE queue per job, ONE reader: `Job#event_queue` is shared by the job and its
worker, and the worker thread is its only reader - it admits, peeks, dispatches
and discards, and the queue ENFORCES that (the staged window records the thread
that first admitted, and a staged step from another thread raises). The main
thread may only `post`, plus the emptiness/kind probes. A force-stop is the one
hand-over: `Worker#stop` releases the claim once the worker's thread is gone, so a
reader that outlives it (`Job#take_value`, a rebuilt worker) claims the window
instead of raising at a thread that can never stage again. `Job#deliver` posts a
value as a QUEUED VALUE (`QueuedEvent::VALUE_KINDS`: `:note` for a submit the
user typed, `:deliver` for an answer or a finished dependency's result) and both
are HELD until a claim point takes them (see the save-requests section). The KIND is
stated once, at the delivery, and never guessed back out of the payload. A
caller never touches the thread.

Increment 3 deleted the per-turn `Worker.run` form: the run's ONE `MainLoop` drains
the queue. The CLI no longer builds a worker at all: the loop acts on
`shown_job.worker`. A worker belongs to its JOB - `#start` sets `job.worker` and is
called ONCE per job; a second `#start` on a live worker would spawn a second thread
and is refused. A job a live worker drives is never `:finished`: `Job#mark_running`
re-opens it, so a turn's `:done` ends the TURN and the registry's retain rule only
ever drops a job nobody is driving.

**Every job with a harness has a worker** (owner rule, 2026-12):
`HarnessFactory#attach` calls `JobRegistry#worker_for` right after the harness is
attached, so the thread that reads the job's queue exists from the job's first
moment - not lazily on the foreground's first use. A restored or background job
with no reader was the defect that made a save ask to it unconsumable.

## Request events: a mini-turn inside the live turn

A `RequestEvent` (issue #286 increment 4, `lib/request_event.rb`) is a command's
ask delivered on `@await_work` while a turn is live. `run_round` drains the
request items already queued and runs each as a mini-turn (`service_request`)
BEFORE pushing the turn's `:done`: the `:done` finishes the JOB, so servicing
after it - or pushing a `:done` from the mini-turn - would finish the job
mid-turn and drop the turn's result.

## A worker error: one line out, the frames into harness.log

A worker thread owns no console (single-thread I/O rule), so an exception raised
inside a round cannot be printed where it happened. It travels as one
`:error_ctrl` event carrying `"Class: message"`; `MainLoop#drain_tick` collects it
and `CommandHandler#report_turn_error` states it as the `:kind` role with origin `task error`
(issue #474, increment 22), so `UI::Renderer` draws the bracket - the emitter holds
the message alone, which is what lets a replay redraw the line from the record rather
than inherit this emitter's prefix.

That line is the whole story on the CONSOLE by design: a multi-line backtrace
there would be interleaved with the turn's own output. It is NOT the whole
story anywhere else, which was the bug - the frames died with the thread, so a
crash reported as `[task error] NoMethodError: undefined method 'record' for
nil` left nothing to trace it back from. `Worker#record_worker_error` logs the
exception WITH ITS BACKTRACE via the harness logger (the session's
`harness.log`) from inside the rescue, so the trace exists where the failure
occurred. The event is pushed FIRST: a logger that cannot write must not swallow
the error line the user is owed. A harness with no logger (a spec double, a worker
run with `harness: nil`) still yields the one-line error - logging is additive,
never load-bearing on the error path.
The logger is a REQUIRED kwarg now (issue #286): every Worker, registry and
tool is built with one, so `record_worker_error` calls it directly - no
`respond_to?` probe, no stderr fallback.

## Structured log

There is ONE OutputBuffer per run (issue #286). A worker is built ON a job, and the
job owns the buffer (`Worker#initialize` reads `job.buffer`), so every put the drain
loop makes lands in the same record a save reads - no harvest step, no second store.
At the registry layer (issue #286) each job gets its OWN buffer, so this becomes the
buffer of the foreground job. A worker with no buffer to use builds none: `buffer:`
is required, so a caller (the harness, the registry, or a spec double) must supply
one. The drain loop is the single main-thread writer; the worker thread never
touches the buffer
(single-thread I/O rule). The single writer enforces the
buffer's own saved window right after a tail put (`OutputBuffer#keep_window`).
See `doc/output_buffer_design.md`.

## Spinner ownership - the runner decides, trivially

The drain loop shows the spinner while the SHOWN JOB is working: a job whose
worker is in a round is working, and its spinner must be visible whether or not
an event queue happens to be empty at that instant. Gating the frame on an
empty queue was the bug (issue #286): a submitted `/compact` or `/retry` spends
its wait with its own round still queued, and a BACKGROUND job's events fill the
registry inbox constantly, so gating there made the shown job's spinner flash on
and off while that job idled. A `:spinner_detail` event re-points what the
current wait looks like (message + optional suffix) and keeps the spinner alive
after that batch - it is the wait's live view, so it never clears the line it is
re-pointing. The erase that hands that line over to output belongs to the PRINT
(`MainLoop#print_line`), not to the drain tick's FIRST event: a batch that opens
with a `:spinner_detail` - what streaming makes routine, the wait re-pointing
itself on every chunk - used to print everything later in that batch behind the
frame, clipped at the terminal width (issue #614). The erase is written only when
a frame actually occupies the row (`UI::Spinner#clear_line`), so a spinner that was
re-pointed but never drawn clears nothing, and the frame returns on the next tick
while the job is still working.

**An IDLE job draws a line too** (issue #286, "always spinner mode"): the run's tick
renders a status line every time, so an idle foreground is not a blank console. That
idle frame is the PROMPT line re-drawn (`MainLoop#modeline_text` as a bare frame: fixed
glyph, no elapsed clock, no badge, no "...") rather than a separate "Idle" message - two
different lines would have to be kept in sync by hand, and the turn's spinner is a
different object built fresh when a turn starts. A line drawn IN PLACE is erased before
the read that replaces it. See `doc/unified_loop_design.md`.

A re-point describes ONE wait. The runner remembers it only so a spinner
rebuilt inside that same wait keeps its message instead of falling back to the
bare default; it is NOT a turn-wide state to be cleaned up. So every wait
emits its own `:spinner_detail` when it starts - whoever finishes a wait does
not have to clear anything, because whoever starts the next one overwrites it.

The re-point is the spinner's live state, and the head cell holds it (issue
#286). The ORDER in `MainLoop#store_and_render` is the point: the raw event content
lands in the buffer HEAD first, and the spinner content is then built FROM that
head cell - not from the event. The head is the single source of the live state,
so the spinner and any refreshed remote sink read the same object. The rebuild
path (`ensure_spinner_running`) reads the newest spinner head cell, so the head
is both the live view and the memory a rebuilt spinner replays.

Harness code never starts or stops spinners - it just emits `:spinner_detail`
(or nothing at all) and is done. Tool execution renders output, it does not
wait, so its OUTPUT never re-points the spinner. The EXECUTION, though, is a
wait: a tool that waits (a slow command, a consent dialog, a model safety check)
leaves the outbox quiet, so the drain loop animates - and what it animates is the
detail the last wait left behind, i.e. the LLM request that already finished, so
a long tool run reads as "Sending (model)..." (issue #362). A tool round therefore
announces itself: `Harness#announce_tool_call` names the TOOL before the call
runs, and `CommandRunner#announce_run` replaces that with the run's own handle
while the child process runs. (The tool-call announce is `ToolCallRunner#announce`;
`Harness#announce_tool_call` was the pre-#286 name of the same step.) The suffix
of a tool wait is the context estimate and NO rate segment - no request is in
flight, so there is no speed to show.

The LLM-request wait is announced by `SessionManager#request_spinner_detail`,
which `TurnContext#announce_request` calls before EACH request of the tool loop
(the only caller of it) - see issue #283.

A ROUND announces itself the same way: `Worker#run_round` emits one
`:spinner_detail` naming the round kind before its block runs (`:compact` ->
"Compacting session", `:retry` -> "Re-sending the message chain", `:prompt` ->
the loop's default). A round that will NOT run announces nothing: `/retry` with
nothing to replay reports it as the command's own note and submits no round, so
no spinner is started for work that never happens. Without it a round whose work emits no re-point of its own
(an idle `/retry`) would run with NO spinner at all: the announce is the only
event such a round ever emits, and the wait after it is silent. The block's own
re-point (a `/compact` names the message count and the live context suffix)
lands after it and overwrites it, as every wait's re-point does.

A round that is announced but never RENDERED is a drain problem, not a spinner
problem: the announce only reaches the console if `MainLoop#run` is draining that
job at all. A submitted round the loop never drained showed no spinner no matter how
many `:spinner_detail` events it emitted (see `doc/unified_loop_design.md`).

The spinner's own segments (elapsed turn time, posture badge) come from
the runner too, always as callables: the drain loop rebuilds the spinner
whenever a wait goes quiet again, so anything the spinner computed itself
would restart on every rebuild. Only the runner knows how long the turn has
been running (issue #277). The badge is `MainLoop.mode_badge` - one bracket per
NON-default posture - and it is the SAME builder the idle prompt line uses, so a
posture cannot read differently in the spinner and the prompt (issue #387).

## Console injection

The run's `UI::Console` (an explicit stdout/stdin pair) is handed to the
MainLoop, which is the only writer: spinner frames, text output and dialog
prompts all go through it, so a test captures everything through one
StringIO-backed console. A worker never receives it - `Worker#prepare` takes the
harness and nothing else. The loop's renderer is resolved per render from the
SINK's palette (so a mid-session /palette switch reaches the next line) plus the
run settings' markdown knobs.
(so a mid-session /palette switch keeps working) plus the run settings'
markdown knobs.

## Ctrl+C

While `MainLoop#run` runs, SIGINT is trapped so an interrupt targets the loop,
not a random thread. Ctrl+C during a LIVE turn is a TURN abort: the worker is
`Worker#abort`ed (no background work survives the turn), the loop prints
`[interrupted]` and re-prompts - the SAME worker thread is still running, so
there is nothing to revive. Ctrl+C AT the idle read (no live turn) is the quit
gesture: it re-raises for the CLI's cleanup path, like Ctrl-D.

`abort` posts `:stop` on the worker's OWN EventQueue and raises `StopSignal` into
the thread ONLY when a round is live: an idle worker takes the `:stop` from its own
pop, discards the work staged before it, and keeps polling. `Worker#stop` (the run's
shutdown) posts `:shutdown` - the only event that ends the loop - and gives the LOOP
the rest of ONE grace to read it, killing the thread only if it did not. The raise
goes in only when a round is live to unwind (`abort`'s rule): a raise that lands as
an idle loop is leaving ends the thread on the SIGNAL and leaves the event unread.
The kill stays the fallback for a thread that ignored the event, and the staged
window is handed back with it.

A `:stop` that reaches a round ALREADY blocked in `#request` (a pending dialog)
lands at that round's next safe point, where the sweep cannot run it: a control
signal carries no block. It stays staged and the loop's next claim applies its
discard rule (issue #716, `doc/unified_loop_design.md`). The same rule keeps the
THREAD alive: the abort's `Thread#raise` frequently arrives after the round it
targeted had ended - answering what a turn owes is what ENDS a turn blocked in a
request - and a `StopSignal` that missed its round is absorbed by the loop,
because the thread ends on `:shutdown` alone and a job whose worker died has no
reader for its queue.

`Worker#stop` answers what the turn OWES before stopping it. STOP is not an answer,
so a blocked requester that got STOP instead of a value raises "the turn was stopped
while waiting for response". An interrupted turn therefore delivers
`Job::INTERRUPTED_ANSWER` to every request it left owed:

- A request this worker issued (`#request` posted, no answer yet) blocks on its
  **reply channel** (`@pending_reply`, see issue #424 below), not the inbox. So
  `stop` pushes the interrupted answer onto that channel and clears the owning
  job from the owed set so the same answer is not also queued into its inbox.
- A request owned by ANOTHER awaiting job blocks on that job's inbox; `stop`
  delivers the interrupted answer via `Job#respond` (the single answer primitive).
- STOP lands on the worker's own EventQueue, never the job inbox. The job inbox
  stays the drain loop's reader-side queue, so a steering note resident there is
  never mistaken for a wake-up.

The join grace is short (`DEFAULT_STOP_JOIN_TIMEOUT`, 0.5s): a worker thread blocked
in a long call (the LLM read) never reads the STOP, so the old 5s join was why
Ctrl+C stalled ~5s before killing it.
ONE budget covers both of `stop`'s waits - the round's unwind and the loop's read of
the `:shutdown`: `wait_for_turn_end` takes an absolute deadline, so the join that
follows gets only what the unwind left.

## Request replies - a dedicated channel (issue #424)

A `#request` blocks until the main thread answers it. It used to `pop` the worker's
inbox, which assumed the front item WAS the answer - the strict-sync assumption
that broke when steering notes share that inbox (issue #424). With the registry
path (production), a steering note typed earlier in the turn is routed into the
foreground job's inbox (`route_input`/`Job#deliver`); if that note is at the front
when a dialog request pops, the dialog receives the note-hash as its "choice" and
the real answer leaks to the next request.

The fix: a worker issues at most one request at a time (it is single-threaded), so
`#request` opens a private `@pending_reply` queue and blocks on THAT. Only
`#respond` and `#stop` ever write it, so a note (which stays in `@inbox`) can
never be mistaken for the answer. `@inbox` keeps carrying steering notes (the
drain loop reads them); a worker's deliveries arrive on its own
`@await_work` via `Job#deliver`. Multiple workers asking the user a question
do not conflict: each has its own reply channel. (Async answers from sub-agent
jobs are a separate future concern; on master `requested_by` is never set, so no
inbox value is legitimately delivered to a live `#request`.)

One mutex (`@reply_lock`) guards the handshake across the three thread kinds that
touch the channel (the worker, the main thread, ACP threads): `#request` creates
AND captures the queue under the lock and pops the CAPTURED queue (a concurrent
teardown cannot nil it out from under the pop); `#respond` checks-and-pushes and
`#answer_owed_requests` answers-and-clears, each under ONE lock.

Each drain tick PEEKS `stdin.input_pending?` (nil on streams that do not
support it); if the user is at the keyboard the MAIN thread opens a
`UI::Editor` - tty gets Reline multiline (Enter = newline, submit key = one
note, Esc = draft kept, Ctrl-D on an empty buffer = abort the turn), non-tty
gets one line per read (a pipe has no submit key). The note is acked and stored
on the harness (`Harness#user_note_text=`), where `Harness#call_llm` injects it
into the chain before the next LLM call.

`input_pending?` is a core `io/console` peek that only reports a keypress once
the tty hands bytes over one at a time. A cooked tty (measured on Linux/KDE;
issue #473) buffers a whole line, so a lone keypress never fired the peek and no
editor opened. `MainLoop#run` therefore holds a real-tty stdin in raw mode for the
wait (`raw!(intr: true)`, restored by `cooked!` in its `ensure`); the hold is
guarded to a stream answering `#raw`, a true `#tty?`, AND `#input_pending?`, on a
host that supports the hold (see the host gate below).

The host gate is the load-bearing part (issue #473 follow-up). The first fix
(c65d59d) gated on `#input_pending?`, the capability `read_pending_note?` consumes,
on the theory that raw mode is a pure cost wherever the peek never runs - but
that mis-read Windows: msys2 (the owner's box) DOES answer `#input_pending?` and
opens the editor there. On a Windows console `raw!(intr:true)` cannot make
Ctrl+C a signal at all (Windows has no POSIX ISIG), so the held `0x03` byte is
read by the peek as a keystroke - the note editor opens and the turn never
aborts. The hold is therefore a POSIX-tty tool, not a capability: the guard is
a host gate (`MainLoop.raw_hold_host_supported?`), so on a Windows host the stdin
stays cooked and Ctrl+C aborts as it did before #473, while the Linux/KDE raw
hold stays where it helps. A redirected stdin and every spec stdin (StringIO,
pipe, plain Object) still fail the `#raw`/`#tty?` guards.

## Save requests are queue events, not flags

A save ask travels the same road as every other ask: `Job#request_save` posts
a `:save` event onto the job's own queue and the job's worker performs the
write on its own thread (`Worker#perform_save` ->
`SessionManager#save_job_session`). The worker takes a `:save` where it sits:
an idle worker on its next dispatch, a live one at the round's next safe
point (`service_block_events` picks it out of the staged window rather than
letting it queue behind the events before it). The old shape was a
`TurnMailbox` save FLAG flipped by the main thread - the queue event replaced
it, so no main-thread write of worker-side state remains and the mailbox
itself was discarded (its note half was already the job's queue). The main
loop's heartbeat (`MainLoop#post_save_beat`, `SAVE_HEARTBEAT_INTERVAL`) posts
one ask per job per interval so a job whose own safe points are rare still
persists at a steady cadence.

This is also what makes a mid-run `/save` safe: `SystemSaver#save_run` asks a
job whose worker has a ROUND RUNNING instead of reading its chain from main, so
the chains main writes are ones no thread is MUTATING. A worker parked with no
round mutates nothing, so main writes that job itself rather than queueing an
ask nobody needs. Measured with a worker appending to its own chain during a
`save_run`: the write came from the job's own thread, never main.
`SystemRecord#conversation_size` applies the same `turn_live?` rule to its
index-side chain read.

The commit-time ack cannot know whether the note will still be in time. A
submit typed while a round is LIVE (a tool wait, a blocked request) is HELD for
the job - `Worker#dispatch` parks it in the staged window - and claimed at the
live turn's request boundary: `TurnRunner` claims via
`SessionManager#take_held_notes` -> `Job#take_held_notes` and injects the text
as a mid-turn note into the request about to leave, so it rides THAT request.
A finished round NEVER claims one: doing so is what smuggled a steering note
into an unrelated later prompt. A submit that lands while the FINAL request is
in flight cannot steer that answer; it is reported by the NEXT
`SessionManager#run_prompt` through `Harness#report_discarded_note` with a
`#note` warn line naming the case AND the text, so the user knows WHICH line to
resend (issue #430; #450). `/retry` deliberately keeps a held submit - it
continues the same turn.

A PEER delivery has the same two-sided claim. A live turn claims it at its request
boundary like a note (`Job#take_held_notes`, injected as `Message from another agent`).
The IDLE half is a `:relay` round: when the worker is idle and
`Job#pending_peer_deliveries` is positive, the loop posts itself a `:relay` event and
`SessionManager#run_peer_messages` claims the texts (`Job#take_peer_messages` -
deliveries ONLY, so a held submit the user typed keeps its place as a turn of its own)
and injects them into a turn of their own. Without that claim a delivery that arrives
between turns sits staged until the NEXT prompt throws it away (the Step A field-test
failure: a child answered and nothing reached the model). A leftover PEER message is
reported by `Harness#report_unread_peer_message` - never as a discarded user note.

A submit with NO live turn is a TURN, not steering. The worker reads its own
state: `@turn_live` is false, so `Worker#dispatch` runs the text through
`SessionManager#run_prompt` as a round of its own, and it keeps draining the
staged submits in arrival order (`EventQueue#take_next_staged`) so a queue the
user filled while the worker idled becomes that many turns - never a note
smuggled into some later prompt, and never discarded. A value the job wants to
read itself comes back through `Job#take_value`, which admits arrivals until one
carries a value and moves past a round or a control event instead of returning
it.

Because nothing else is ever parked on stdin, dialogs served by this same loop
route their tty choice line through the SAME `UI::Editor`: one code path,
nothing to race for the keyboard. See also
`doc/reline_cursor_and_enter_handling.md` for the editor mechanics.
