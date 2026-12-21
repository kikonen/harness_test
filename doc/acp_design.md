# ACP support (issue #756)

Expose the harness as an [Agent Client Protocol](https://agentclientprotocol.com)
agent over `stdio` so editors/clients (T3 Code) can drive it as a custom
provider: JSON-RPC 2.0, one message per line (NDJSON), protocol **v1**.

## Layers

- `lib/acp/connection.rb` - the transport: reads NDJSON from an input IO,
  dispatches every REQUEST on its own thread (a slow `session/prompt` must not
  block the read that carries `session/cancel`), serializes all writes under a
  mutex, joins in-flight handlers at EOF. Errors map to JSON-RPC codes
  (`lib/acp/errors.rb`, standard codes plus `-32002` Resource not found).
- `lib/acp/agent.rb` - the v1 method surface: `initialize` (negotiates v1,
  advertises `loadSession: false`, `sessionCapabilities: {options: {}}`, no
  auth methods), `session/new` (validates `cwd`, returns a session id;
  normalizes the client's `mcpServers` and hands them to the bridge; applies
  initial `configOptions`), `session/options` (what a session would start
  with - creates and changes nothing, touches no MCP server),
  `session/set_config_option` (applies one option, answers the COMPLETE list),
  `session/prompt` (runs the bridge, answers with `stopReason`),
  `session/cancel`. It owns the session map and never touches the harness.
- `lib/acp/mcp_servers.rb` - translates the wire `mcpServers` entries (stdio
  `command/args/env`, `http`/`sse` `url/headers`, pairs as
  `[{name, value}]`) into the hashes the harness MCP config declares. A
  malformed entry is skipped with a reason (never fatal - one bad client entry
  must not fail the session); values stay literal (no `${ENV}` expansion, a
  config-file rule). `initialize` advertises `mcpCapabilities: {http, sse}`.
- the BRIDGE - the harness-side adapter (increment 2), responding to
  `open_session(session_id, cwd, mcp_servers)` (called at session/new: the
  session's entry exists, its job is still unbuilt), `config_options(session_id
  = nil)`, `set_config_option(session_id, config_id, value)`,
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

## Bridge mapping (from the loop's own seams)

- A prompt turn is `JobRegistry#route_input(job_id, text)` (or
  `CommandHandler#handle` for slash-command handling); the turn's end is the
  `:done` event on the registry inbox (`round: :submit`), whose `:result` is
  the final assistant text - that maps to an `agent_message_chunk` followed by
  the `session/prompt` response (`stopReason: "end_turn"`).
- Tool activity rides the job's buffer events between submissions; they map to
  `tool_call` / `tool_call_update` updates.
- One ACP session maps to one retained job; submits queue as further turns on
  the same job, so multi-turn conversations need no extra state. The job is
  built lazily at the first prompt: a session that is never prompted (a
  client's probe) costs an entry, not a harness.
- `session/cancel` posts the stop the loop already has (`/stop`-style), so a
  cancelled turn answers `stopReason: "cancelled"`.

## Stdout discipline (the protocol's lifeline)

Everything that is not JSON-RPC must never touch stdout: the top-level
`puts` in `harness.rb`, the console bound to `$stdout` in `CLI#initialize`,
banner/spinner/goodbye lines, `history_manager.rb`'s `puts` all move to stderr
or get silenced in ACP mode. The ACP writer owns stdout exclusively.

## Consent

The harness's own consent system (command allowlist, dialogs) has no ACP
equivalent until elicitation (`session/request_permission`, client fs/terminal
methods) is mapped - a later increment. Until then ACP mode runs under the
project's configured posture; the consent code itself is never weakened.

## Increments

1. Transport + method surface + specs (this layer; no CLI flag yet).
2. DONE: Bridge + `--acp` flag + a scripted client smoke test (initialize ->
   session/new -> session/prompt -> session/update -> end_turn), verified live
   against the configured model.
3. DONE: config options - the model selector over `session/options`,
   `session/set_config_option` and initial `configOptions` on `session/new`.
4. Streaming + tool_call updates from the loop's event stream.
5. Elicitation / permission mapping, `session/load` via the harness's
   session store.
6. `acp-tck` compliance pass + end-to-end test against T3 Code.

Known limits after increment 3: one turn at a time across sessions; a session's
`cwd` runs in the process workdir (warned when it differs); consent/dialog
requests are declined (logged) instead of surfaced.

Specs: `spec/lib/acp/connection_spec.rb`, `spec/lib/acp/agent_spec.rb`,
`spec/lib/acp/bridge_spec.rb`.