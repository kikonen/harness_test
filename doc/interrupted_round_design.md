# A round that ends mid-flight: the calls it left open (issue #792)

`TurnRunner` appends each tool result to the session's OWN message array as the call
completes (`lib/turn_runner.rb:25`, `:189-192`), so a round that unwound part-way through
a batch leaves its remaining calls with no result beside them. Nothing downstream repaired
that: `TurnContext#request_chain` handed the chain over as it was, and a chat server is
handed an assistant message whose `tool_calls` have no matching `tool` messages - a shape
it rejects, or one the model reads as a conversation ending mid-call.

The shape is also what makes a job look retryable. `Session#pending?` is true for exactly
it, `Job#retryable?` reads that, so the idle line advertised `[retry?]` and `/retry` re-sent
a chain the server would refuse.

---

## The repair is at the request, not at the interrupt

`TurnContext#request_chain` closes the open calls before the chain leaves. It takes no
argument: the session's chain is the ONE chain of a request, so what the repair writes and
what leaves the door are read from the same place. That is the one point every TURN request
passes, so it covers every way a round ends mid-flight with the same line of code:

- an abort or Ctrl+C mid-batch,
- a hard kill, and the session restored from whatever the last save wrote,
- a chain saved before the fix existed.

Closing the batch where the interrupt happens (an `ensure` in the turn loop) would cover
the first and miss the other two, which are the ones a save/resume produces.

At request time an open call can only be a leftover: a live round's own batch is complete
by the time its next request goes out, so the repair never reaches into a round that is
still running.

The two other senders of a chain are NOT repaired: the compaction summary and the safety
check's fork ride the chain as it is (the prefix-cache rule, `doc/compaction_cache_design.md`),
so `/compact` on a chain an abort left open still fails - until a turn sends it and the
repair lands. Whether those senders should repair too is a separate decision.

## A result is inserted beside its call, not appended

`Session#close_unanswered_calls` inserts each result just after the tool messages that
already answer that call's batch (`Session#result_slot`). Appending would be wrong for the
chain that has MOVED ON - Ctrl+C mid-batch, then the user prompts again. What the chain
looks like when the next request goes out:

```
appending (wrong):                inserting (right):

assistant  tool_calls: [c1, c2]   assistant  tool_calls: [c1, c2]
tool       c1                     tool       c1
user       "never mind"           tool       c2
tool       c2                     user       "never mind"
```

A `tool` message after a `user` message is the shape the server rejects anyway. Inserting
keeps the results in call order, beside the call they answer.

At most ONE batch is ever open, and only on the last assistant message carrying calls: a
later round cannot begin without the repair closing the earlier one. So
`unanswered_tool_calls` FINDS that batch instead of collecting open calls from every
assistant message. It cannot just read the END of the chain either - `run_prompt` adds the
prompt BEFORE its pre-send save (`lib/session_manager.rb:153`, `:156`), so a kill in that
window restores a chain carrying the batch mid-chain with a user message after it.

Only the messages AFTER the batch count as answers: a result follows its call, so reading the
whole chain would let an earlier batch's result stand in for a later call reusing its id.

The repair is durable - it writes the session's own chain - so the next save carries the
closed batch and the repaired chain is what a resume reads back.

## What the model is told

Each closed call takes `TurnContext::OPEN_CALL_SKIPPED`, beside the precedent for
model-facing feedback text (`UNSOLVED_TEXT_CALL_FEEDBACK`): the model has to learn the call
never ran, not silently read a result it never produced. `Session#close_unanswered_calls`
takes the note as a parameter, so the chain layer names no reason of its own.

---

## The other half of #792 is still open

A save cannot write a BUSY worker's chain: `SystemSaver#ask_busy_worker?` posts a `:save`
ask to a worker blocked in `Worker#request`, whose queue is not serviced until the blocked
`@pending_reply.pop` returns - so the ask never runs and what is on disk predates the round.
A job killed mid-dialog therefore resumes with a chain carrying no trace of the question,
and no repair at request time can invent it. That is a SAVE defect; `doc/session_layers_design.md`
owns the record's shape.

A fix that re-presented the pending dialog from the saved chain (PR #788, for #772) was
built and dropped: a dialog with no `@awaiting` wait behind it is invisible to every reader
of "is this job waiting on a human" (`MainLoop#outstanding_dialog_count`,
`Worker#answer_owed_requests`, `JobRegistry#live_peer?`, `Acp::Bridge#answer`), so it was a
console-only second answer path with no real waiting cycle. The diagnosis is on #772.