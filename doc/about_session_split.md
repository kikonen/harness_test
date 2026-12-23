# The /about and /session split

Two commands, one routing rule (issue #786): a fact about the RUN goes to
`/about`, a fact about the SESSION goes to `/session`. Neither repeats the
other's facts, so the two views never disagree about the same field.

---

## The rule

- `/about` - GLOBAL facts: model and endpoint, image posture, output palette,
  streaming, working directory, process id (with the kill hint), both consent
  postures, MCP status, and the input tips. Everything a run IS, whatever the
  conversation inside it holds.
- `/session` - SESSION facts: session id, tag, log file, session started,
  message counts, user prompts, the pending `/retry` prompt, last request
  stats.

A new fact routes by its owner, not by its label: the session id prints beside
the pid in the startup banner, but it names THIS conversation's record, so it
is a session fact. The process id is the reverse - one per run, so `/about`
owns it; the banner keeps the bare number, `/about` repeats it with the kill
hint once the banner scrolled away (issue #527).

## Shape

Both commands render ONE field/value table (issue #474's `:table` list - the
row data stays in the record, so a browser sink re-renders it). Every fact is
a row, including the consent sentences: a long value wraps inside its cell,
which reads better than full-width "Field: value" lines under the table.
`/about` adds the input tips as a "Tips:" bullet list - the header names the
block, so a bullet carries no "Tip: " prefix.

The session id, tag and log file are supplied by the command from the run's
locator: `Session` is the per-LLM conversation and owns no process or path
knowledge. `/about` reads the same run state the banner used (issue #607).

## Why two commands and not one

Issues #776 (the "session" term covers five different things) and #762 (each
ACP connection gets its own session context) give "session" a real role: a
separate conversation context with its own record. A merged view would have to
answer "which session?" for its session-specific rows, so the split keeps each
command's scope single.
