# agent.spawn returns empty and self-closes (agent.explore works)

Symptom observed in a live session, now **confirmed** with a headless repro and
fixed. Filed under #286 because it concerns the conversable peer (spawn) path.

## Symptom

A conversable peer started with `agent.spawn` returns an EMPTY first result and
then auto-closes itself (`agent.list` shows "no open peer jobs" right after).
The one-off path `agent.explore`, which shares the same `SubAgent` worker, works
normally. The empty result is independent of the task (arithmetic vs a git
query), so it is not a ping/pong protocol quirk and not the follow-up leg - a
fresh spawn fails on its FIRST turn.

## Root cause (confirmed)

A regression from the cascade-close landed in the lifecycle commit "agent
lifecycle: cascade-close peers, cap spawn depth, show depth": `Job#finish` began
calling `JobRegistry#close_open_children(id)`, which posts a `:close` for every
still-open job whose `requester_id` is the finishing job.

The run's main job has `launch: nil`, so `closes_on_done? == true`: every time a
parent TURN ends, the worker pushes a `:done` (round `:submit`) for the main
job, and `JobRegistry#record` calls `finish(main)`. That `finish` now cascade-
closed the peer: `record` of the `:close` does `finish(nil)`, so the peer
delivers an EMPTY result to the requester and closes itself. The peer is killed
the instant the turn that spawned it ends.

`agent.explore` escapes because a one-off peer finishes on its OWN task round
`(:done, round: :task)` before the parent's turn `:done` drains, so by the time
`close_open_children(main)` runs the explore peer is already `finished?` and is
skipped (`!child.finished?`). A spawn peer, open by design, is not.

## Why the earlier "before AND after the merge" note was wrong

That note (from the observing session) said it reproduced on master both before
and after the lifecycle branches. It did not: `close_open_children` only entered
`Job#finish` in the lifecycle commit. Before it, `finish(main)` never cascaded,
so a spawn peer stayed open and its first answer was correct. The mid-session
change in behaviour was the merge landing, not a restart.

## Fix

`Job#finish` cascades `close_open_children(id) unless registry.foreground?(id)`.
The foreground job's round `:done` ends its TURN, not the job - it reopens for
the next prompt - so its conversable peers must survive it. Real teardowns still
cascade: an explicit `:close` (agent.close) closes a non-foreground job and
cascades; a `retain` trim-drop and `remove_job` call `close_open_children`
directly (a foreground job is never trimmed, and delete refuses the foreground
and the main job).

## Repro / regression test

`spec/lib/job_registry_spec.rb` ("a foreground turn ending does not cascade-close
its open spawn peer") drives the real `record` path with no LLM and asserts the
peer stays open after the parent's turn `:done`. It runs from a fresh clone.
