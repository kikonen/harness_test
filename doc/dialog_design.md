# UI::Dialog: choice input, free text, and I/O routing

Design of `lib/ui/dialog.rb`: how a dialog renders, what the choice line
accepts, how free text rides along with a selection, and how the dialog is
served when called from a worker thread. Note colour kinds live in
`doc/dialog_colors_design.md`; the shared Reline editor mechanics (Enter,
Esc, Ctrl-D, paste guard) live in `doc/reline_cursor_and_enter_handling.md`.

## What a dialog is

A title (what it is about), a set of options, and a standard "Cancel" option
that is ALWAYS present. Each option has a title, an optional description, and
a value. The value of the selected option is returned; picking Cancel or an
EOF dismiss returns `CANCEL_VALUE`.

## Choice line: option numbers only

The choice line is option numbers only - bare `1`, several in one line
(`1 3`, `1,3`) when multi-select is on, or the cancel number plus a one-line
reason (`5 no, and because X`). Single-select is multi-select with one number.

Any text on the choice line that is NOT `<cancel> <reason>` is stray input (a
paste accident): it re-prompts and is never a selection, a note, or a cancel.
There are no per-option inline notes. An out-of-range number is rejected with
an explanatory line and re-prompts, so a mistyped choice is never silently
reinterpreted.

## Cancel is always explicit

Only picking the Cancel option (alone or in a selection), an attached
`<cancel number> <note>` line, or EOF decides a dialog by cancelling it. In a
non-multi-select dialog, Cancel mixed with another option re-prompts.

## Free text ("Additional details")

When free text is enabled the dialog gets an explicit numbered "Additional
details" option, selectable alone, alongside other options, or alongside Cancel
(`2 3 4` = options 2+3 with a note; `5 4` = cancel with a reason). Picking it
enters a multi-line text block: type or paste, finish with a blank line; EOF
cancels the whole dialog; an empty block re-prompts.

The typed details ride along as `[FREE_TEXT, text]` appended to the result, so
possible return shapes are: the bare value, an array of values, `[FREE_TEXT,
text]`, `[value, [FREE_TEXT, text]]`, `[:cancelled, 'reason']`, or
`[:cancelled, [FREE_TEXT, 'reason']]`.

## The dialog is a mode of the main loop (#740)

A dialog the LOOP serves (a worker's `:dialog` request - a grant prompt or a
`ui.dialog`) is a third mode of the tick, beside the turn and the idle line:
the header prints once (`start_dialog`), the status line becomes the dialog's
own frame - a fixed glyph, the ask's title, a count of the dialogs held behind
it - and every tick peeks for a keypress before entering the editor - the SAME
input path the idle prompt and the steering note use (`InputPath#read`, the
shared multi-line editor). The frame's job tag is the SHOWN job's, like every
frame's: the status line's tag names the shown job, and the asking job is
named on the dialog head and by `/dialog`. The mode's state is loop state - the
`@dialogs` queue, whose HEAD is the dialog being served (#778) - so output
scrolling the header away never loses the ask: `/dialog` re-prints it and lists
what waits behind it.

While the mode is open, one submitted block is routed like every other line:

- a bare line is the ANSWER - `Dialog#resolve_choice` parses it (option
  numbers, `<cancel n> <reason>`), exactly as before;
- a `/command` or `!cmd` line goes to the run's ONE dispatcher
  (`CommandHandler#dispatch`) and the dialog STAYS open - a bang or a posture
  toggle no longer costs the answer;
- an editor round-trip (Esc, Ctrl+G) keeps the text as the draft, prefilled at
  the next read;
- Ctrl+D / EOF dismisses the dialog as `CANCEL_VALUE` - the asking job learns
  the user declined and the RUN keeps looping; a dialog never ends the run.

The "Additional details" block is still `collect_details`' own nested read -
routing it through the same editor session is a follow-up. The direct
`perform_direct` body (no worker: tests, CLI use) keeps its own choice read on
the `gets()` / single-line editor path (`tty_input?` gates it on the stdin
being the process's real terminal stdin, so a fake `tty?` stream in tests
stays on the dumb `gets()` path).

## Single-thread I/O rule

When called from within a worker thread, `show` routes the entire interaction
through the worker's request/response protocol so stdin/stdout are used only on
the main thread; the caller MUST pass `ui: nil` (naming `$stdout`/`$stdin` from
a worker thread would be global stream access from the wrong thread). When no worker
is active (tests, direct CLI commands), an explicit `ui:` (a `UI::Console`) is
REQUIRED and used directly - deliberately no defaults and no global lookup, so
a dialog never silently talks to a stream nobody passed in. `perform_direct` is
the shared body, reached both by `show` (no worker) and by the main thread when
servicing a `:dialog` request.

## Grant dialogs

A GRANT dialog can never be denied for a background job: denying the consent
would stop the job from working at all, so the consent path stays live for it.
`grant?` reports which kind this is.

## Background dialogs escalate to the user

A background job (a sub-agent) that asks for a `ui.dialog` is a request for a
HUMAN to confirm: a sub-agent that needs its PARENT answers through `agent.send`
instead, so a `:dialog` request that reaches the main loop is precisely the
"only a person can answer" case. `MainLoop#handle_request` therefore serves it to
the user on the main thread (the same `perform_direct` path a background consent
uses), rather than cancelling it in silence as it once did.

A live foreground turn is NOT a reason to hold one: the ask belongs to a PERSON,
and holding it behind a turn is what left a sub-agent parked with nothing on the
status line while its parent looked normal (#753). ONE ask is on screen at a
time and the rest wait behind it, in ONE priority list - `@dialogs`, whose head
is the dialog being served (#778). Every change of head presents the new ask
(context replay when the asker is not the shown job, then its header), so no ask
waits with nothing on screen. Before asking, the loop prints a short replay of
that sub-agent's own recent work (its buffer tail) so the ask is answerable; the
richer contextual presentation is issue #609.

## A dialog a resume rebuilds (#772)

An ask exists only in memory - the `UI::Dialog` in the queue, the worker's reply
channel, the job's `@awaiting` flags - and no save file carries any of it. A resume
therefore rebuilds it from the CHAIN: the assistant message that asked is saved before
its batch runs, so an unanswered `ui.dialog` call is the question's only durable copy.
The loop scans the registry before its first tick: `Session#unanswered_dialog_ask`
finds the call, `DialogTool#build_dialog` rebuilds the dialog from its arguments, and
the ask joins the queue like any other.

Its answer has no worker to be replied to, so it is written into the chain as that
call's tool result, the batch's other open calls are closed with a note, and the job's
round is posted again the way `/retry` posts it.

The chain is the ONE source: nothing about a pending dialog is recorded beside it.
Where the chain does not carry the ask there is nothing to rebuild - a save cannot
write a busy worker's chain, so the record on disk can predate the question. That is a
SAVE defect, not a dialog one (issue #792); a second record of it would only be a
second source that can disagree with the chain.

## Multiple dialogs in one batch (issue #658)

The model can ask several `ui.dialog` questions in a single tool batch. A later
question can change how the user reads an earlier one, so they should know the
questions travel together: each dialog's head is labelled `[dialog i/N]` (a
standalone dialog keeps the plain `[dialog]`).

The foreground worker blocks on each dialog's reply, so the loop that SERVES a
dialog cannot know how many are coming. The count is only knowable where the
whole batch is visible - `TurnRunner`, the batch owner. It counts the batch's
`ui.dialog` calls and packs each call's batch slot into a per-call **options bag**:
`ToolCallRunner#execute(tool_call, ports, truncated:, options:)` is a generic
dispatcher that splats that bag into the call (`tool.execute(args, **options)`),
so it names nothing dialog-specific and needs no guard - an empty bag is no
keyword at all. The tool unpacks only the keyword it declares
(`DialogTool#execute(args, position:)`). The slot is therefore CALL-scoped data
the batch owner computes and threads, not state parked on any shared object (the
`Worker` knows nothing about dialogs); a batch of fewer than two passes an empty
bag, so a lone dialog reads as plain `[dialog]`.

This is presentation only: the position rides the `Dialog` object, which is built
on the worker thread and rendered unchanged by whichever thread serves it.
