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
`:stop` unwinds a live round and the loop CONTINUES, `:shutdown` ends the loop. An
IDLE worker is simply a thread pending in the pop: there is no park state, no revive
and no kill-and-respawn (the increment-2/3 "parked worker" was replaced by this in
step 4 - the park had no safe point, and a parked thread costs nothing worth saving).
A turn ends with a `:done` event; the THREAD ends only on `:shutdown`.

ONE queue per job, ONE reader: `Job#event_queue` is shared by the job and its
worker, and the worker thread is its only reader - it admits, peeks, dispatches
and discards, and the queue ENFORCES that (the staged window records the thread
that first admitted, and a staged step from another thread raises). The main
thread may only `post`, plus the emptiness/kind probes. `Job#deliver` posts a
value as a QUEUED VALUE (`QueuedEvent::VALUE_KINDS`: `:note` for a submit the
user typed, `:deliver` for an answer or a finished dependency's result) and both
are HELD until a claim point takes them (see the mailbox section). The KIND is
stated once, at the delivery, and never guessed back out of the payload. A
caller never touches the thread.

Increment 3 deleted the per-turn `Worker.run` form: the run's ONE `MainLoop` drains
the queue. The CLI no longer builds a worker at all: the loop acts on
`shown_job.worker` and builds it lazily on first use. A worker belongs to its JOB -
`#start` sets `job.worker` and is called ONCE per job; a second `#start` on a live
worker would spawn a second thread and is refused. A job a live worker drives is
never `:finished`: `Job#mark_running` re-opens it, so a turn's `:done` ends the TURN
and the registry's retain rule only ever drops a job nobody is driving.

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
re-pointing. Data that is about to be PRINTED clears the line first (output
lines must never land under a stale spin frame), and the frame returns on the
next tick while the job is still working.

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
shutdown) posts `:shutdown` - the only event that ends the loop - and kills a thread
that outlived the grace.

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

## The turn mailbox is worker-owned state

`TurnMailbox` (issue #582) holds the in-flight steering note and the
save-request flag. It carries NO mutex, on purpose: every touch
of it is worker-thread code. A write is a claim at a live request boundary
(`Worker#take_held_notes`, `Worker#request`'s reply point, or the turn loop's
own claim via `SessionManager#take_held_notes`), a read is worker code (the
turn loop's injection point), and a discard is a worker round
(`SessionManager#run_prompt` runs inside a round). The main thread reaches
the mailbox only by posting a queued event, and a queued event is executed by
the worker's own thread. A mutex here would be evidence of a cross-thread
touch the loop is meant to make impossible - if one ever seems needed, the
design is wrong, not the mailbox.

`Job#request_save` is the one exception the flag exists for (issue #548): the
main thread flips a boolean so a save request can reach a RUNNING job's own
thread without that thread's chain ever being read cross-thread. A flip is a
single assignment, not a shared structure.

The commit-time ack cannot know whether the note will still be in time. A note
typed while a turn is live (a tool wait, a blocked request) is HELD for the job
(`Job#deliver`, `Job#request_pending?`, `Job#turn_live?`) and claimed only at a
live request boundary: the turn loop's own boundary (`TurnRunner` claims via
`SessionManager#take_held_notes` and injects the note into the request about to
leave - the note rides THAT request), the reply point of `Worker#request` (the
answer to the request the worker was blocked on), or `Worker#service_held_notes`
while the turn is still live. A finished round NEVER claims a held note: doing so is what
smuggled a steering note into an unrelated later prompt as a phantom mid-turn
note. A note that lands while the FINAL request is in flight cannot steer that
answer and is discarded by the NEXT `SessionManager#run_prompt` (kind
`:leftover`) via `Harness#discard_pending_user_note` with a `#note` warn line
naming the case AND the note text, so the user knows WHICH steering line to
resend (issue #430; #450). `/retry` deliberately keeps a pending note - it
continues the same turn.

A note submitted with NO live turn is HELD, not rejected and not written to a
mailbox slot nobody injects: the queue has no note rule, so the idle worker
admits it and parks it in the staged window, and the NEXT prompt's round claims
it at its own live request boundary (`Worker#service_held_notes` ->
`Job#take_held_notes`). A held value is never re-posted (a re-post is a
busy-loop) and never executed as a round. A value the job wants to read itself
comes back through `Job#take_value`, which admits arrivals until one carries a
value and moves past a round or a control event instead of returning it.

Because nothing else is ever parked on stdin, dialogs served by this same loop
route their tty choice line through the SAME `UI::Editor`: one code path,
nothing to race for the keyboard. See also
`doc/reline_cursor_and_enter_handling.md` for the editor mechanics.
