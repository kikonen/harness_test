# The await tool (jobs.await, #773)

The wait ladder, one rung per fact:

- **sleep** (`time.sleep`, #750) - TIME: no event to wait for, a bounded blind
  pause.
- **await** (`jobs.await`, #773) - an EVENT this turn needs now: block until
  the named job - or the first / every job of a set - delivers, or the deadline
  passes.
- **yield** - the free wait: end the turn; a job's answer or finish wakes an
  idle worker through the delivery path by itself. Every rung's description
  points here first when the model can afford it.

## Mechanism (verified against master)

The worker thread is the ONLY admitter of its own event queue, so while a tool
blocks, arrivals sit unadmitted and nothing wakes the tool. `jobs.await` turns
that around: the tool runs on the worker thread, so it may admit the queue
itself under a bounded deadline (`Job#await_deliveries`) - the blocking
`admit_next` IS the wake; a sleep loop would never see arrivals. The admit is
bounded to `Job::DEFAULT_POLL_TIMEOUT`, the worker's idle cadence: an
unbounded timed pop slept past pushes and never woke (measured, Ruby 4.0.7),
and a bounded one lets an abort's `StopSignal` raise land between iterations.

Claim = consume. The deliveries the tool waited for leave the staged window and
are counted out (the `#take_peer_messages` pair, via `Job#await_deliveries`),
so the turn's request boundary (`Job#take_held_notes`) never reads them twice.
Every OTHER arrival stays staged: a mid-turn submit is the turn's next
steering note, another peer's answer waits for the chain - exactly what every
long tool call already does. A set taking its FIRST delivery consumes the
winner only; the losers stay staged for the normal claim points.
The dead-check reads the registry and the inbox probe, never the staged
window: the wait selects and claims by identity (`#drop_staged`), so the
window keeps arrival order for every event it does not claim - a held submit
keeps its place among the deliveries beside it. A death is only final once
the inbox is drained: a delivery posted in the same instant as a finish or a
removal is admitted on the next tick and wins over the verdict.

## Contract

- `jobs.await(job_id, timeout)` - default 120s, capped at 300s (sleep's cap);
  an over-cap request is clamped and the return says so (only when a wait
  actually happened).
- `job_id` is ONE id or a SET of them. A set takes `all: false` (the
  default): the FIRST delivery among them wins - by arrival, not id order -
  and the others stay staged. `all: true` waits for EVERY job and returns one
  delivery per job; a partial all-wait names the job that stayed silent and
  lists the deliveries that did arrive - claimed either way.
- A delivery already held is claimed before any lookup: a job that finished
  and was dropped from the registry still left its answer there - which also
  VALIDATES its id in a set, where a registry lookup would no longer know it.
- A job that can NEVER deliver is named, not waited for: gone from the run
  (removed, or trimmed past retention) - "job #N is gone from the run" - or
  FINISHED with its answer already claimed - "job #N already finished and
  delivered - nothing is left to wait for". A finished job whose delivery is
  still staged is claimed at once, and finish is terminal: no round runs on a
  finished job again. The common deaths already deliver - an errored round
  ends in a `:done` the requester receives (nil result, "(no value)"), a
  close finishes with a delivery.
- A job delivers to ITS requester: awaiting someone else's job is refused up
  front ("delivers to job #M, not to you"), not learned through a timeout.
- A timeout is honest, not fatal: "did not deliver within Ns - a late
  delivery still arrives as a peer message". A finished job may deliver no
  value: said so, "(no value)".
- Abort unwinds the wait (`StopSignal` is an `Interrupt`; ToolCallRunner
  rescues only StandardError).
- A-awaiting-B + B-awaiting-A: only the timeout breaks it - the accepted
  shape of the issue's open question.

## Manifest

`jobs.await` is granted to `sub_agent` by exact name
(config/tool_manifests.yml); main/command/timed/sub_agent_writer are `full`.
Registered unconditionally - awaiting is not launching, so no `may_spawn`
gate.

Refs: #773 (the story), #750 (sleep), #414/#181 (the background jobs the
ladder would hang from), #775 (roles - which row a waiter is).
