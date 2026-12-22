# Sleep tool design (issue #750)

A native pause: `time.sleep` blocks the calling worker for a bounded number of
seconds and returns. No shell process, no consent path - the model used to pay
both for a plain `sleep` through `run.command`.

## Shape

- `lib/tools/sleep_tool.rb`, registered by ToolRegistryBuilder for every kind
  the manifest admits (`main`/`command`/`timed` are `full`). Granted to
  `sub_agent` as the `time.*` namespace - sleep and the clock are both inert
  (no workspace access, no consent path), and that kind's manifest has no
  `run.command`, so without them a sub-agent has no pause primitive at all
  (#750) and no clock. The wait-for-parent rule lives in the tool
  description, which reaches every kind.
- Cap `MAX_SECONDS = 300` ("low minutes"): a wrong value stays a pause, not a
  stall. An over-cap request is CLAMPED and the return says so, rather than
  erroring and burning a round trip.
- Non-positive or non-numeric `seconds` is an error line, not a wait.

## Interrupt

The wait is a plain `Kernel#sleep` on the worker thread. A turn abort raises
`Worker::StopSignal` into that thread (`Worker#abort`), which interrupts the
sleep; `ToolCallRunner#execute` rescues only `StandardError`, so the signal
unwinds the round like any other interrupt. Nothing in the tool catches it -
swallowing an abort would let the turn continue after the user cancelled.

## Status head

The tool pushes its own `:spinner_detail` ("sleep: Ns") at the source - the one
universal channel (#747). The runner's announce already names the tool; the
push names the duration.

## The manifest is the one source (the #750 test exposed a leak)

The owner's first test hit: `time.sleep` "listed in `tools.list` but not
present in my callable function schema". Two causes, one fix each:

- The `sub_agent` manifest did not name `time.sleep` - the grant above fixes
  it (the kind's only pause primitive: no `run.command` there either).
- `tools.list` / `tools.search` were built against the PRE-filter registry,
  so for a manifest-narrowed kind they reported tools the job may not call.
  For `full` kinds registered == admitted, which is why the leak stayed
  invisible until `sub_agent` exposed it. ToolRegistryBuilder now rebinds
  both meta-tools to the admitted set: every tool surface - callable schema,
  list, search - is the manifest-filtered set.

## Scope

For a genuine fixed pause (a rate limit, a cooldown, letting a poll settle).
NOT the way to wait on a peer: a peer's answer or finish wakes an idle worker
by itself (delivery), so the right move is to end the turn and be woken. The
tool description carries that rule to the model.
