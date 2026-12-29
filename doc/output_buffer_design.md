# OutputBuffer: structured output design

Design notes for `lib/output_buffer.rb` - the append-only record of everything
the harness shows the user, split into the two parts issue #286 needs: the TAIL
is the durable history, the HEAD is the live state. There is ONE buffer per run,
held by the harness as a temporary home; the registry owns one buffer per job.
Single-thread I/O rule.

---

## The key idea

Worker-thread code NEVER writes to an IO stream. Instead it appends a typed,
origin-tagged entry to the buffer. The main thread (the CLI drain loop, and
later a TUI) advances a read waterline (`#drain`) and renders whatever is new.
This replaces fire-and-forget "puts to stdout" with a durable, inspectable log
of `{type, origin, content}` blobs:

- `type` - what KIND of output this is (`:response`, `:stats`, `:plan`,
  `:status_ok`, `:system`, `:error`, ...), so a renderer can style it distinctly.
- `origin` - WHERE it came from (`:session_manager`, `:turn_engine`, ...). For a
  STATUS entry it is the tool or caller NAME (`"file.read"`, `"shell.run"`,
  `"access"`): the bracket label a renderer needs in order to rebuild the line.
- `content` - the text itself. A status entry may hold a MULTI-LINE message (a
  pasted multiline command); the renderer turns that into several console lines
  with a gutter, but the entry stays ONE plain string.

## Two parts: tail and head (issue #286)

The record and the live view are not the same thing: one is durable history a
renderer can re-lay out, the other is the state still arriving, so they cannot
be one list. There is ONE buffer per run, and tasks still die, so only one
task's streams are ever live in it; the registry gives each retained job its own
buffer, so a cell stays identified by origin + type within that buffer (issue
#286). The buffer is therefore
two parts:

- **tail** - the durable history. Append-only, `Entry` objects,
  **IMMUTABLE BY CONSTRUCTION**. This is the half a renderer can re-lay out: a
  remote page refreshed later redraws from the tail, so the tail must never hold
  a string already chopped for today's terminal.
- **head** - the live state of the streams still arriving: one mutable cell per
  stream, replaced as it grows. A stream cell is the WHOLE stream so far, so a
  refresh reads it as one snapshot instead of rebuilding it from a pile of
  chunks. Immutability holds for the **tail only**; a head cell is mutable on
  purpose.

`#put` decides the part by the mode the CALLER states (`HEAD_MODES`): a live
update says `mode: :append` (the content arrives in chunks) or `mode: :replace`
(a re-point of the live status). A call with no mode states a FINAL item and is
committed to the tail. That is the invariant that keeps the split honest: **the
head must never be the only copy of an answer.** `HEAD_TYPES`
(`:spinner_detail`) is the type that is transient by nature and lands in the
head with no mode, so the drain loop keeps its old call shape.

Head cells are keyed by **`(origin, type)`** (owner decision, 2026-11-14),
resolved through the drain-loop binding. A single task can hold SEVERAL head
cells live at once - the spinner cell AND the LLM streamed-response cell, both
from `:session_manager` - so origin alone is not enough: it would collapse those
two streams into one cell. `#cell(origin, type)` reads one stream;
`#commit(origin, type)` promotes that one cell to the tail.

The job is NOT a key part inside `@head` (owner decision, 2026-11-14): each
retained job has its own buffer, so a cell is identified by origin + type within
that buffer and the job is supplied by WHICH buffer is read. A head cell's full
identity from the registry's point of view is `(job, origin, type)`, where `job`
selects the buffer - it never enters this buffer's own key.

`#commit(origin, type)` promotes a finished cell to the tail as ONE immutable entry
holding its final content and removes it from the head. A stream that keeps going
after a commit starts a new cell, so the head never holds both the history and
the live view of the same stream.

Polling is per part: the tail has the read waterline (`#drain`), the head has a
per-cell dirty flag (`#dirty_head`) - a replaced cell is not an append, so a
waterline cannot express it. `#pending?` is true when either half has something
new to show. The tail has TWO limits, per buffer and configurable (issue #286):
`max_memory` bounds how much of the tail lives in RAM and gates the
consumed-front trim, `max_saved` is the window a session save writes.
`max_saved <= max_memory`, so the saved window is always inside what memory
holds, and `max_memory` never cuts a PENDING entry - a renderer that polls later
still sees everything it has not read. `max_memory`, `#keep_tail` and `#restore`
apply to the tail only; the head is bounded by its own rule (it is current state,
never an accumulation) and is never windowed.

## Ownership

There is ONE buffer per run. It is held by the TurnEngine as a TEMPORARY home (the
registry owns it per job); a worker reads that buffer off its job (`job.buffer`), so a
worker does not own a separate store any more. The DRAIN LOOP is the single writer
(one put per output event it reads from the outbox); worker-thread code NEVER
touches the buffer directly. A future TUI can read the buffer as a durable,
inspectable record of everything shown to the user.

The permanent owner is the registry, which retains several jobs at once, and each
retained job has its OWN buffer (owner decision, 2026-11-14). The key stays
`(origin, type)` inside each buffer: the job is supplied by WHICH buffer the cell
lives in, so it is not a field of the key. A foreground switch is then a question
of which buffer is active - see `doc/task_model_design.md`.

## Threading

Main-thread-only access. The task thread communicates through the outbox and
never reaches the buffer; every put/drain in production is driven by the single
drain loop on the main thread. There is therefore no synchronization here - it
would be dead weight. If a future TUI ever reads the buffer from a second thread
while the drain loop writes, put a Mutex back at that point.

## Resume replay (issue #458)

The buffer is the single record of everything the user SAW, so it is what a
RESUMED session redraws: the user's own submitted line is just another entry
(role `:user`, so UI::Renderer labels it), alongside the model/tool side of the
same turn. There is no separate "echo" mechanism - replay is a re-render of the
buffer tail through the same `UI::Renderer` the live drain loop uses, so the
redrawn exchange looks like the original one (labels, colors, markdown posture
all respected).

Ownership at the run level (issue #286): the run record is the FOREGROUND job's
`OutputBuffer`, held by the `JobRegistry` - not by the TurnEngine, which is a
single-LLM turn engine and "cannot be both". The CLI owns the registry, builds
it from the resolved buffer limits and registers the main turn as job #0.
A worker reads the buffer off its job (its own job's buffer under the registry), so
the drain loop's output already lands in the record a save reads - there is NO
harvest step (`#absorb_turn` is gone, it existed only to copy between two
stores). The single main-thread writer records each user prompt directly
(`JobRegistry#record_user_prompt`) and enforces the buffer's own saved window
right after a tail put (`#keep_window`). `save_session` (given the run's
registry) writes that window's tail (`JobRegistry#replay_tail_for_save`, the
`Entry#to_h` form) into the session JSON; a resumed run rehydrates it with
`JobRegistry#restore_replay_tail` (an `OutputBuffer#restore`) before the drain
loop first runs, and the CLI banner redraws it.

- Replay reads the **tail** only, so the head is never replayed: a spinner
  re-point and a still-growing stream are live state, not part of the durable
  record. There is no harvest: the single writer put final items straight into
  the tail.
- `#keep_tail(n)` keeps the run record a WINDOW (default 30 entries, config
  `resume: replay_entries:`; 0 disables the whole path). The read waterline is
  pulled back when a window drop removes already-consumed entries, so a later
  drain still yields what survived.
- A session saved by an older build (or with 0 entries) has no tail to redraw;
  the banner then prints nothing.

