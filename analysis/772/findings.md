# #772: what a pending dialog leaves behind

Verified by reading the tree at `ad8f02c`, before the fix. This is the diagnosis the
issue recorded; what was built from it is described in `doc/dialog_design.md` and
`doc/session_layers_design.md`.

## The ask lives in three places, none of them on disk

1. The `UI::Dialog` object, passed by reference through the `:__request__` event and
   held in `MainLoop#@dialogs` as `{ job_id:, dialog:, draft:, read_now: }`
   (`lib/main_loop.rb:78`, `:821-836`).
2. The worker's `@pending_reply` `Thread::Queue` that the answer is pushed into
   (`lib/worker.rb:560-575`).
3. The job's `@awaiting` / `@awaiting_kind` flags (`lib/job.rb:114-115`, `:287-307`),
   set by `Worker#request`.

A save writes none of them. `SessionManager#job_session_json` writes
`version, created_at, user_prompts, last_stats, active_profile_id,
param_overrides`; `SystemRecord#index_entry` / `#job_record` write id, kind, status,
result, edges, launch, dependencies. There is no field for a pending dialog, an
`awaiting` flag, or "waiting on a UI question" anywhere in the saved files.

## The asking job's status while it waits is `:running`

`Job::STATUSES` is `pending / running / interrupted / finished` (`lib/job.rb:36`).
The "waiting for a human" state is not a status - it is the in-memory `@awaiting`
pair above. So the one fact a resume would need is exactly the fact the record
does not carry.

## Two save moments, two different losses

**Mid-run save (`/save`, the heartbeat) while a dialog is open.** The job's chain is
not written AT ALL. `SystemSaver#ask_busy_worker?` (`lib/system_saver.rb:172-178`)
skips any job whose worker has a live round and posts a `:save` ask instead; a worker
blocked in `Worker#request` has `@turn_live == true` (`lib/worker.rb:356`), so it
takes that branch - and its event queue is not serviced until the blocked
`@pending_reply.pop` returns (`lib/worker.rb:569-570`). The ask sits there. What is
on disk for that job is its PREVIOUS save, which predates the round and so carries no
trace of the question.

**Exit save.** `MainLoop#run`'s ensure stops the workers (`lib/main_loop.rb:158-160`)
BEFORE `CLI#auto_save_session` (`lib/cli.rb:229`). `Worker#answer_owed_requests`
answers the blocked request with `Job::INTERRUPTED_ANSWER`, which makes `request`
raise and unwinds the round (`lib/worker.rb:571-573`). The save then runs with the
workers stopped, so the chain IS written - and it ends on the assistant message
carrying the `ui.dialog` tool_call, because `Session#add_assistant_message` runs
before the batch executes (`lib/turn_runner.rb:169`) while the tool results are
appended only after it (`:190-192`). `Session#add_assistant_message` is a plain
in-memory append (`lib/session.rb:81-84`), so that dangling tool_call is the only
durable copy of the question that was asked.

`SystemRecord#saved_status` writes `:interrupted` for a `:running` job with no live
round, and `Job#restore_status` maps `:interrupted` and a legacy `:running` back to
`:pending` (`lib/job.rb:275-284`).

## What the resumed run shows

`CLI#restore_jobs` (`lib/cli.rb:424-465`) rebuilds every saved job, restores its
status and replay tail, and re-links requesters. It creates no dialog, marks nothing
awaiting, and prints nothing about a job that was mid-ask. The job comes back
`:pending` with a chain ending on an unanswered `ui_dialog` call.

That chain shape is precisely `Session#pending?` (`lib/session.rb:42-49`: an
assistant with `tool_calls` and no results), which is precisely `Job#retryable?`
(`lib/job.rb:166-172`). So the resumed job advertises `[retry?]`, and `/retry`
re-sends the chain as-is - the model's own unanswered question with no tool_result
beside it. Nothing tells the user the job was waiting for THEIR answer; the
`[retry?]` badge is the only trace, and it does not say what is unanswered.

## Verdict

The dialog is lost silently, and the job is left in a legitimate, servable status -
so this is not the stuck-`:running` shape the earlier resume fix addressed. The
concrete oddities after a resume are: the question is gone with no notice, the job
reads as merely "retryable", and `/retry` re-sends a chain whose last assistant
message has a tool_call with no result.

## What was decided

**Re-present from the chain.** Answering a re-presented ask CONTINUES the job: the
answer is written into the chain as that call's tool result, the batch's other open
calls are closed with a note, and the job's round is posted again the way `/retry`
posts it.

A second record of the pending dialog (`awaiting_dialog` in `job.json`) was built and
then dropped. A fact has one source and the chain is that source; a second source that
disagrees is worse than none, and this one already disagreed - the exit save clears
`@awaiting` during `stop_all_workers`, BEFORE the save runs, so the flag was false
while the chain carried the ask. It could only be true after a MID-RUN save, and only
mattered if the process then died without an exit save. The gap that leaves - a save
cannot write a busy worker's chain, so the record on disk can predate the question - is
a SAVE defect, not a dialog one, and is filed as #792 rather than papered over with a
field.

One hazard the issue did not mention, found while designing it: tool results are
appended to the session's own message array per call (`lib/turn_runner.rb:25`, `:192`),
so a dialog that blocks mid-batch leaves its SIBLINGS open too - and a batch of several
`ui.dialog` calls (#658) blocks on the first, leaving the rest unasked. That is why the
answer closes the whole batch rather than just the one call.