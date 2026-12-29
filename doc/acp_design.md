# ACP support (issue #756)

Expose the harness as an [Agent Client Protocol](https://agentclientprotocol.com)
agent over `stdio` so any ACP client - an editor, an agent runtime - can drive it
as a custom provider: JSON-RPC 2.0, one message per line (NDJSON), protocol **v1**.

## Layers

- `lib/acp/connection.rb` - the transport: reads NDJSON from an input IO,
  dispatches every REQUEST on its own thread (a slow `session/prompt` must not
  block the read that carries `session/cancel`), serializes all writes under a
  mutex, joins in-flight handlers at EOF. Errors map to JSON-RPC codes
  (`lib/acp/errors.rb`, standard codes plus `-32002` Resource not found).
- `lib/acp/agent.rb` - the v1 method surface: `initialize` (negotiates v1,
  advertises `loadSession: true`, `sessionCapabilities: {options: {}}`, no
  auth methods), `session/new` (validates `cwd`, returns a session id;
  normalizes the client's `mcpServers` and hands them to the bridge; applies
  initial `configOptions`), `session/load` (restores a session this agent
  served before, replays its conversation, answers - see below),
  `session/options` (what a session would start with - creates and changes
  nothing, touches no MCP server),
  `session/set_config_option` (applies one option, answers the COMPLETE list),
  `session/prompt` (runs the bridge, answers with `stopReason`),
  `session/cancel`. It owns the session map and never touches the harness.
- `lib/acp/mcp_servers.rb` - translates the wire `mcpServers` entries (stdio
  `command/args/env`, `http`/`sse` `url/headers`, pairs as
  `[{name, value}]`) into the hashes the harness MCP config declares. A
  malformed entry is skipped with a reason (never fatal - one bad client entry
  must not fail the session); values stay literal (no `${ENV}` expansion, a
  config-file rule). `initialize` advertises `mcpCapabilities: {http, sse}`.
- `lib/acp/session_store.rb` - the durable half of the session map: which
  harness run and job a client's sessionId belongs to (see below).
- `lib/acp/updates.rb` - the run's event stream translated into
  `session/update` payloads: the tool boundary, each round's text and
  reasoning, and the turn's end.
- `lib/acp/replay.rb` - a SAVED chain translated into the same payloads, for
  the replay a `session/load` owes the client.
- `lib/acp/permissions.rb` - one `UI::Dialog` translated to one
  `session/request_permission` and the client's outcome back to that option's
  own value; a dialog a single choice cannot carry is refused here, not mangled.
  The wire side of the question is `Connection#request`, the agent's only
  request to the client.
- the BRIDGE - the harness-side adapter (increment 2), responding to
  `open_session(session_id, cwd, mcp_servers)` (called at session/new: the
  session's entry exists, its job is still unbuilt), `config_options(session_id
  = nil)`, `set_config_option(session_id, config_id, value)`,
  `load_session(session_id, cwd, mcp_servers, &emit)`,
  `prompt(session_id:, cwd:, blocks:, mcp_servers:, &emit)` and
  `cancel(session_id:)`. Opening registers the session's MCP servers with the
  factory (settings dedupe by name; config wins), BEFORE the job is built -
  the registry reads the declared list at build time and the shared Mcp
  manager connects each server once per run.
  `emit.call(update)` sends one `session/update` notification.

## Config options (model selection)

The agent advertises `sessionCapabilities: {options: {}}`, so clients may read
the options before the first prompt (`session/options`) and set them on
`session/new` (`configOptions` entries) and mid-session
(`session/set_config_option`); both answer the COMPLETE option list. The one
option this agent publishes is the run's model profile catalogue - the harness
`models:` list as a `category: "model"` select, `currentValue` the profile the
session runs (the client's last choice, else the job's live profile, else the
run default). A choice made before the job exists waits on the bridge's entry
and lands when the job is built; on a live job it switches through
`SessionManager#switch_profile`.

Spec rules the agent follows: an initial entry that is schema-bad (missing
`configId`, value not matching its `type`) or duplicates a `configId` rejects
the whole `session/new` with `-32602`; an entry valid in shape but naming an
option or value the agent cannot apply is IGNORED with a warning (the option
keeps its default). `session/options` with an unknown `sessionId` answers
`-32002`. Boolean options are never emitted (they need a client capability
this agent does not offer).

## Session updates (increment 4)

The bridge ticks the registry inbox for its own job and hands every event to
`Acp::Updates`, which answers with the payloads to send:

| harness event | session/update |
| - | - |
| `:tool_call` start | `tool_call` - id, name, kind, `in_progress` |
| `:tool_call` end | `tool_call_update` - completed/failed + the result |
| `:response` | `agent_message_chunk`, one per LLM round |
| `:plan` | `agent_thought_chunk` |
| `:done` | closes the calls still open, then the answer if no round sent one |

The tool boundary is an event of its own (`:tool_call`, emitted by
`ToolCallRunner#execute` around every call and again in its rescue, so a tool
that raises still closes). It is a CONTROL type - in `Job::CONTROL_TYPES` and
`Worker::CONTROL_EVENTS` - so it is never buffered or drawn on the console: the
console keeps showing the tool's own status line, and only an ACP client reads
this. The existing events are not enough: `:spinner_detail` is shared with the
worker's round and every dialog, `:tool_plan` is one gated line per batch, and
`:status_*` never fires for a tool that raises.

Tool INPUT is not forwarded (`rawInput`): an argument bag can hold a whole file
or a credential, and the client gains nothing the run's own log does not have.
Tool output is bounded by `OutputBudget.log_excerpt` (2 KB), the bound the log
line already uses.

## Bridge mapping (from the loop's own seams)

- A prompt turn is `JobRegistry#route_input(job_id, text)` (or
  `CommandHandler#handle` for slash-command handling); the turn's end is the
  `:done` event on the registry inbox (`round: :submit`), whose `:result` is
  the final assistant text - the FALLBACK answer, for a turn whose rounds sent
  no text of their own - followed by the `session/prompt` response
  (`stopReason: "end_turn"`).
- Tool activity rides the `:tool_call` boundary event, and each round's text
  and reasoning are chunks of their own, so a turn shows its work as it runs.
- One ACP session maps to one retained job; submits queue as further turns on
  the same job, so multi-turn conversations need no extra state. The job is
  built lazily at the first prompt: a session that is never prompted (a
  client's probe) costs an entry, not a harness.
  A submit that lands while the session's OWN turn is live is the exception:
  it is a steering note, not a turn (below).
- `session/cancel` posts the stop the loop already has (`/stop`-style), so a
  cancelled turn answers `stopReason: "cancelled"`.

## Loading a session (issue #768)

A client that restarts its agent does not open a fresh session: it kills the
process and calls `session/load` with the sessionId it was handed before, and a
client with no fallback hard-fails when the agent does not advertise the
capability. That is the self-improvement loop - restart so the agent picks up
new code, keep the conversation - so the capability is advertised and answered.

The spec (`session-setup`, v1): restore the context, connect the MCP servers,
**replay the whole conversation as `session/update` notifications**, and only
then answer. The answer carries no sessionId (the client named it) and may
carry `configOptions`. A session the agent does not know gets `-32002`.

The mapping problem is what makes it hard: after a restart the bridge's
in-memory session map is gone, and the new process knows nothing about the id.
So `Acp::SessionStore` writes it down the moment a job exists:

    .harness/sessions/<run id>/acp.json   {"<acp sessionId>": {"job_id": 0}}

One file per RUN, beside the session it describes, written BEFORE the first
turn so a kill mid-turn still leaves it. A load globs every run's map and takes
the newest match - each restart maps the same id into a fresh run's dir, so the
last write is the conversation that is live now.

The job is then built WITH its resume data: the saved run's system half merged
with the job's own record, the shape a `--resume` hands a job. The system half
is optional - an ACP run writes each job's own files as its turns end and the
system half only on the way out, so a killed run usually has the chain and no
index, and the job's record still reads. The restored job is saved under the
NEW run's session dir, so the next restart reads it back.

`Acp::Replay` translates that chain into the same payloads the live turn uses:
user text, the assistant's reasoning then its text, and each tool call opened
and closed. Tool input and output are NOT replayed, for the reason the live
stream does not forward them either.

## Mid-turn steering

A `session/prompt` that lands while the session's OWN turn is live is not a
turn: it is a note for that turn. The bridge routes it to the job's queue
(`JobRegistry#route_input`) WITHOUT taking the turn lock, so the worker parks it
and `TurnRunner` claims it at the turn's next request boundary - the seam the
console's held submit rides - and injects it as a
`"User note (mid-turn): ..."` user message. The turn continues and the
in-flight tool's work is never unwound.

Four decisions carry it:

- **A bare note is answered immediately.** v1's `stopReason` describes how a
  TURN ended and a note ends none, so an accepted note answers `end_turn`: it
  reads as accepted without claiming a turn. Holding the response until the
  turn ends (the v2 RFD's "a held prompt's response stays pending until
  insertion") was the alternative - it leaves the client's request pending
  with no way to learn the note landed, and v2's `messageId` acknowledgment
  is the real answer.
- **The note is echoed.** It goes back to the client as one
  `user_message_chunk` `session/update`, the payload a `session/load` replay
  uses for a user message, so the client sees the note enter the chain.
- **A cancel SETTLES the turn.** `session/cancel` over a LIVE turn answers the
  pending prompt `cancelled` at once and leaves the worker running - the
  pending prompt is the turn's own or, once a note claimed the round, the note
  waiting for it. Answering fast is not a courtesy: the client waits for that
  answer before it sends the message that follows, so a cancel that leaves the
  prompt open keeps the note from ever arriving.
- **A note that answered a held cancel waits for the round.** The cancel
  already answered the prompt that carried the round, so this note is the
  session's only pending prompt and the round it redirects runs on under it.
  Answering it at once would leave the model's answer landing as updates for a
  turn the client believes is over - which is how a real run lost one. It
  waits for that round's `:done` instead, so the answer arrives under a prompt
  the client is waiting on, and the drain's own exit releases it when nobody
  else can. A cancel over a WAITING note settles again: the note is the
  pending prompt and is answered `cancelled` at once, and the prompt that
  follows claims the round - T3 pairs the cancel with the next prompt for
  every mid-turn message, so a cancel with a note waiting is a redirect too.

The worker left running is held for `CANCEL_WINDOW` (2 s) before it is aborted:
a prompt inside the window is the note this cancel was carrying, and one that
never comes is a real STOP, which stops. The window is a bet on timing, because
nothing on the wire separates T3's redirect from a user pressing STOP:
`session/cancel` is a notification carrying no reason, and T3 never fills the
`_meta` slot it could carry one in. The bet is one-sided on purpose - a note
that arrives late falls through to the abort and loses nothing the abort would
not have lost, while a STOP no note answers costs at most the window of work
it no longer gets. Each steered note logs the gap it answered, so the window
can be tuned against the gaps that actually arrive.

The settled round still owns the registry inbox - ONE queue, and a worker that
raises a request blocks on its own reply - so a drain thread of its own keeps
serving it: requests answered, events recorded AND sent on the session's own
channel. A round outlives the prompt that carried it, so what it says next is
the client's to see, and the prompt waiting for it above carries the round's
end. The drain ends on the round's `:done`. One drain serves a round: a
cancel over a round a drain already serves opens its window without starting
another, for a second drain would spin on the inbox the first one still owns -
a per-session flag marks the drain as running and the drain clears it on its way out.

T3 sends the pair at all because it does not steer a generic agent: a mid-turn
message reaches it as `session/cancel` then `session/prompt` (20 such cancels
across the run logs). Why it cannot be made to send the prompt alone, read out
of its own bundle: `AcpAdapterV2.steerTurn` steers only when its flavor's
`steersWithPrompt(initializeResult)` is true or the flavor supplies a native
`steering` hook, and `makeAcpAdapterV2` has exactly three flavors - Antigravity
(`agentInfo.version >= 1.5.0`), fx and Kiro. This harness is the `acpRegistry`
driver, which defines neither, so the gate lives on T3's driver table and no
`agentInfo` the agent advertises turns it on.

The answer a cancel owes is what T3 waits for: `interruptTurn` fires the
runtime's cancel and then waits on the ADAPTER's turn `completed` deferred for
10 s, and that deferred settles when the in-flight `session/prompt` returns.
Settling answers it at once, so only the abort is delayed, by the window. (The
runtime's own cancel timeout
belongs to `cancelBehavior: 'wait-for-prompt'`, set by Antigravity and fx
alone; a generic agent is built with `interruptPromptOnCancel: false`, a cancel
T3 never waits for.)

The abort is not an ACP invention: `Bridge#cancel` calls the same `Worker#abort`
the console's Ctrl+C rides (`MainLoop#abort_turn`), so what a cancelled round
leaves behind - the in-progress tool's result uncommitted, the assistant's
`tool_calls` unanswered - is the run's own behaviour, not something the bridge
adds. Repairing those calls is #792's work and would serve both paths.

A round that ignores the abort - work blocked in a C call the interpreter
cannot interrupt - is force-stopped (`Worker#stop` ends its thread) and the job
gets a replacement worker, so the next prompt runs as a fresh turn instead of
parking into the cancelled one (`Bridge#abort_round`; `MainLoop#abort_turn`
escalates the same way for the console).

## Stdout discipline (the protocol's lifeline)

Nothing that is not JSON-RPC touches stdout - the ACP writer owns it exclusively.
Three seams hold that: `turn_engine.rb`'s top-level error paths write to `$stderr`;
`CLI#initialize` gives the console a `UI::LogSink` under ACP, so every terminal
line the run would print (banner, spinner, goodbye, a dropped-jobs aside, a save
warning) lands in the SESSION LOG - a file the harness owns, whose path the
startup line names, unlike stderr, which is the client's to keep or drop; and
`HistoryManager` reports a failed load or save to that same log instead of
printing it (#827). Redirecting what the console WRITES cannot break a prompt:
`UI::Console` reads through its own `stdin`.

## Where the run's state lands

`.harness/` - the session log, saved sessions, the memory and plan stores - is
created under the PROCESS's working directory, never under the checkout the code
lives in. A client that spawns the agent sets that to its own project dir, so an
agent run from a worktree still writes its state beside the project it drives.
Logging is unaffected by ACP mode: the same `SessionLogger` the interactive run
uses, one file per process, named after a session id that is MINTED FRESH per
spawn unless the run resumes - which is why the startup line names the log's own
full path.

## Thread names (log attribution)

`SessionLogger` stamps a line with the CALLING thread's name and stamps NOTHING
for a thread that set none, so an unnamed thread's lines carry no attribution at
all - which matters once two sessions run at once. Every thread the ACP layers
spawns is therefore named after the SESSION it serves (`Acp::ThreadName`):

| thread | name |
| - | - |
| `Connection#track`, one per inbound request | `acp-<sessionId>` |
| the drain a cancel starts for a settled round | `acp-<sessionId>-drain` |
| the window a cancel holds the worker for | `acp-<sessionId>-window` |

Session-first, and a role only where there is one: the thread `track` spawns runs
every session-scoped method, not just prompts, so a `-turn` suffix would mislead.
A request that names no session (`initialize`, `session/new`) gets the bare
`acp`, which still stamps its lines.

The id is the SESSION's, not the job's - a worker thread is already `job-<id>`
(`Worker#start`) - so do not "harmonise" these onto `job-`. A `sessionId` arrives
off the wire before anything validates it and a thread name lands inside ONE log
line, so `ThreadName` collapses whitespace to `_` and bounds the id, long enough
to keep any id this agent mints whole. The drain's own failure line needs no
session id in its message: the stamp names it.

## Consent

A worker asking for consent blocks on `Worker#request`; in ACP mode the bridge
owns that inbox instead of the MainLoop, so it ANSWERS the request rather than
letting the turn hang. The asker is the job the event NAMES, resolved from the
registry: a sub-agent's own `ui.dialog` or consent is answered on ITS worker,
over the live session's connection - a request is never dropped for belonging
to another job, which would hang that worker for the rest of the run.
`Acp::Permissions` maps one `UI::Dialog` to one
`session/request_permission`:

- the dialog's title and its notes become the tool call the turn already
  reported as in progress, so the client links the prompt to the tool that is
  waiting instead of showing a second, empty one;
- every option becomes a PermissionOption: a positional `optionId`, the option's
  title as `name`, and a `kind` of `allow_once`, `allow_always` when the
  option's VALUE is a standing grant (`{always_allow: ...}` - the two producers
  that save a command prefix or a host) or `reject_once` for Cancel. `kind` is a
  UI hint only: the harness owns every remembered decision, its allowlist and
  its grants;
- the picked `optionId` maps back to that option's OWN value, which is what the
  tool already expects. A cancelled turn reads as Cancel; an outcome we do not
  understand and an option we never offered are a CLIENT failure
  (`CLIENT_FAILURE`) - a distinct denial, never an approval.

ACP declares what it can carry at start-up: `UI::Dialog.capability` with neither
a typed answer nor several picks. Producers ask before building, so a
`ui.dialog` and a consent with prefix offers are built as ONE pick with no
"Additional details" - the shape `session/request_permission` shows - and reach
the user instead of being declined unseen. The model is told when a question it
asked for several picks was shown as one.

A dialog a permission cannot carry but a form can - one that lets the user type
an answer - goes to `elicitation/create` in form mode when the client advertised
it at initialize. The form is one string field
whose enum is the option titles, Cancel included; the picked title maps back to
that option's own value, exactly as a permission does. A form field holds one
value, so the typed-answer escape hatch ("Additional details") does not ride
along: it is dropped and the log says so. Several picks have no flat-schema form
and stay declined.

Anything still unrepresentable is declined with its reason logged, as is any
dialog when no client channel exists; those answer a CLIENT failure
(`CLIENT_FAILURE`) too - the decline is the harness's, so the user was never
asked. A client that cannot answer (no implementation, an error, a dead
connection, an outcome we cannot map) reads the same way, so one bad client
never fails a turn and the model is not told the user dismissed a dialog it
never saw. Every such answer is a DENIAL - never nil, never an approval: a
caller reads a nil answer as "not denied", which would run the very command the
decline was meant to refuse. The logic BEFORE the dialog is untouched: the
posture, the allowlist and the denylist still decide WHETHER to ask, and a
denylisted command still gets no "Always allow" option. Only the surface that
asks changes.

Unmapped: several picks at once (shown as one), and the client fs/terminal
methods.

What the harness guarantees ends at the client's door. A
`session/request_permission` that REACHES T3 is not one the user necessarily SEES:
T3 resolves the request from its own permission mode before it renders anything. In
full access it answers at once with a pre-selected option - `allow_once` preferred,
`allow_always` the fallback - so a consent is granted with no dialog and a question
is answered with whichever option sits first; supervised mode shows the dialog (both
verified against T3, 2026-12-24). The harness has no lever of its own: the
disposition is the client's policy plus the `toolCall.kind` this agent sends
(`Acp::Updates::KINDS`), and no kind forces a prompt. Two consequences worth knowing:
a client that prefers `allow_once` never accumulates a standing grant, and the run's
log is the only honest record of who answered - "asks the client", "offered [...]",
"-> session/request_permission", "<- response", "client answered <value>".

## Increments

1. Transport + method surface + specs (this layer; no CLI flag yet).
2. DONE: Bridge + `--acp` flag + a scripted client smoke test (initialize ->
   session/new -> session/prompt -> session/update -> end_turn), verified live
   against the configured model.
3. DONE: config options - the model selector over `session/options`,
   `session/set_config_option` and initial `configOptions` on `session/new`.
4. DONE: tool_call / tool_call_update from the tool boundary event, and the
   rounds' text and reasoning as chunks (`Acp::Updates`). Token-level deltas
   would need the `RequestLog#chat` seam and the `TurnEngine#stream?` foreground
   gate, which ACP mode does not have.
5. MOSTLY DONE: consent over `session/request_permission` (a single-choice
   dialog) and a typed-answer `ui.dialog` over `elicitation/create` form mode.
   Remaining: multi-select offers, the client fs/terminal methods.
6. `acp-tck` compliance pass + end-to-end test against a real client.

   DONE (issue #768): `session/load` - the capability, the durable session map
   and the replay. Evidence: `analysis/768/acp_load_probe.rb`.

Known limits after increment 5: one turn at a time across sessions; a session's
`cwd` runs in the process workdir (warned when it differs); a dialog needing a
typed answer only when the client has no form, and several picks at all, is
declined (logged) instead of surfaced; a form drops the typed-answer escape
hatch; a v1 PermissionOption carries no description, so an option's scope note
stays in the run's log.

A cancel answers at once and holds its worker for a 2 s window, so a note that
arrives later than the window finds the turn aborted. A note that answered a
held cancel waits for that round's end, so a client that sends one and stops
reading keeps a prompt pending until the round does.

Limits of `session/load`: only the ACP session's OWN job is restored - a saved
run's sub-agent peers are not; a run whose job dir is gone answers `-32002`
rather than an empty session; the replay carries no tool input or output.

Specs: `spec/lib/acp/connection_spec.rb`, `spec/lib/acp/agent_spec.rb`,
`spec/lib/acp/bridge_spec.rb`, `spec/lib/acp/updates_spec.rb`,
`spec/lib/acp/permissions_spec.rb`, `spec/lib/acp/elicitations_spec.rb`,
`spec/lib/acp/mcp_servers_spec.rb`, `spec/lib/acp/replay_spec.rb`,
`spec/lib/acp/session_store_spec.rb`.