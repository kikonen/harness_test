# Sleep tool design (issue #750)

A native pause: `time.sleep` blocks the calling worker for a bounded number of
seconds and returns. No shell process, no consent path - the model used to pay
both for a plain `sleep` through `run.command`.

## Shape

- `lib/tools/sleep_tool.rb`, registered by ToolRegistryBuilder for every kind
  the manifest admits (`main`/`command`/`timed` are `full`). Deliberately NOT
  in the `sub_agent` list: that kind stays read-only-minimal (it has no
  `time.now` either), and a sub-agent waiting on its parent belongs on the
  delivery-wake path, not on a sleep.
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

## Scope

For a genuine fixed pause (a rate limit, a cooldown, letting a poll settle).
NOT the way to wait on a peer: a peer's answer or finish wakes an idle worker
by itself (delivery), so the right move is to end the turn and be woken. The
tool description carries that rule to the model.
