# MCP client support (issue #48, HTTP/SSE transport #402, /mcp + persistence #405)

The harness is an MCP **client**: it connects to external Model Context Protocol
servers and exposes their tools to the model as ordinary harness tools. It is
**tools-only** (`tools/list` + `tools/call`); resources, prompts, and sampling
are deferred (issue #403).

## Scope and boundaries

- **Client only.** The harness calls servers; it is not itself an MCP server.
- **Two transports.** A server is either a subprocess the harness spawns and
  handshakes with (stdio) or a remote endpoint it connects to over the gem's
  streamable-HTTP/SSE transport (issue #402). Everything above the transport -
  the handshake, `tools/list`, `tools/call` - is the gem's transport-agnostic
  `Client` API, so only `ServerConnection#connect` branches.
- **Tools only.** `tools/list` builds the tool set; `tools/call` runs one.
- **Opt-in.** With no `mcp_servers:` in the config, no MCP code runs at all:
  `Mcp::Manager#load` returns before `require "mcp"`, so the gem is never loaded
  and a run without MCP servers pays nothing for the feature.
- **No OAuth wiring.** The gem ships `MCP::Client::OAuth`; a url entry passes
  `url:` and `headers:` only. Static headers (an `Authorization` value the user
  wrote in the config) are the whole authentication surface today.

## Gem

The official `mcp` Ruby SDK (`gem 'mcp', '~> 1.8'`). It requires `base64`, which
stopped being a default gem in Ruby 3.4, so `base64` is declared in the Gemfile
too - without it `require "mcp"` raises LoadError under bundler.

Its **HTTP** client transport (`MCP::Client::HTTP`, issue #402) requires
`faraday` the same lazy way (`#require_faraday!`) and does not declare it as a
dependency, so `faraday` is in the Gemfile too. Without it a `url:` entry fails
at connect - and NOT with the gem's own "add faraday to your Gemfile" LoadError:
the NameError for the unresolved `Faraday` constant in the transport's rescue
clauses fires first, which is what the failure looks like in the banner
(measured on mcp 1.8.2 / ruby 4.0.7). Only the HTTP half pays for it - a stdio
setup never loads faraday.

The SSE parser is a **third** lazy dependency of that transport: `SSEStream#parser`
requires `event_stream_parser`, which mcp declares nowhere, so it is in the
Gemfile too. Absent, it raises `LoadError` - which is **not** a `StandardError` -
so `Mcp::Manager#connect_server` names it beside `StandardError`. Without that
naming, one server on the legacy SSE path killed the whole run (measured on
mcp 1.14.0: `--resume` died at `CLI#restore_jobs` instead of noting a DOWN server).

Runnable examples of both transports: `examples/mcp/` (its own bundle - its
HTTP example serves too, which needs `rack`, and the harness never serves).

## Config

`mcp_servers:` is a list of servers (config-only; there is no CLI flag - a
server is a declared, persistent setup, not a one-run toggle). Each entry names
ONE server and says how to reach it:

```yaml
mcp_servers:
  - name: filesystem          # tool namespace: its tools become "<name>.<tool>"
    command: npx              # program to spawn (required)
    args: ["-y", "@modelcontextprotocol/server-filesystem", "/path"]
    env: { KEY: value }       # optional extra environment for the server
    enabled: true             # optional; false keeps the entry, reaches nothing
  - name: remote              # HTTP/SSE transport instead of a subprocess
    url: https://example.com/mcp
    headers: { Authorization: "Bearer ..." }   # optional request headers
```

`HarnessConfig::Normalizer.normalize_mcp_servers` requires a `name` and **exactly one of
`command` or `url`** per entry (an entry missing them, or carrying both, is a
config error rather than a silently degraded server - a server the user typed
but that quietly did not load would read as "my tools are there" when they are
not, and a both-transport entry would make the harness guess which one was
meant). A `url` must start with `http://` or `https://`: any other scheme would
fail deep inside `connect` and surface as a broken server rather than as bad
config. `args` defaults to `[]`, `env` and `headers` to `{}`; all are stringified
(an env value must be a string when it reaches the subprocess spawn, a header
value when it reaches the HTTP request).

`enabled` defaults to true and is the only way to switch a server off: `false`
keeps the entry - and its args/env/headers, which deleting it would lose - while
`Mcp::Manager#load` skips it entirely, so nothing is spawned and no handshake

A disabled entry's `${VAR}` references are NOT resolved (issue #422's expansion
applies to an entry that will actually run). "Off for now" usually means the
credential is not configured either, and requiring the variable made a disabled
entry kill the whole run at startup. The reference is kept literal - harmless,
since the value is never sent - and re-expands on the config load that turns the
entry back on. A disabled entry's TRANSPORT is still validated: switching a
server off is not an excuse for a broken entry.

happens. It is still recorded as a `ServerState`, so `/mcp` reports it as
**disabled** rather than DOWN: the two read differently on purpose, since DOWN
means it tried and failed and sending someone to debug a server that was never
tried wastes their time. Only `true`/`false` are accepted; a quoted `"false"` is
a config error rather than being coerced, because `!!`-style coercion reads the
string as true and the one direction a mistake matters - the user believes the
server is off and it runs anyway - would then be silent.

The flag is config-only, like the rest of the entry: a server's tool definitions
go into the payload sent with EVERY request, so they stay fixed for the run
(issue #246). There is deliberately no live toggle.

## Wiring

- `Mcp::ServerConnection` (`lib/mcp/server_connection.rb`) owns one server: the
  transport (`MCP::Client::Stdio` for a command entry, `MCP::Client::HTTP` for a
  url entry), the initialize handshake, the tool list, and the `tools/call`
  round-trip. `READ_TIMEOUT` is a **stdio** knob - the gem's HTTP transport
  accepts no read timeout (its knobs bound a message size and a reconnection
  budget), so an HTTP connection uses the gem's own defaults. It does NOT
  `require "mcp"` itself; the `::MCP::` constants resolve at call time, after
  TurnEngine required the gem.
- `Mcp::ToolAdapter` (`lib/mcp/tool_adapter.rb`) is a `Tool` that forwards to one
  tool on a server. It is registered as `"<server>.<tool>"` so each server is its
  own namespace, and its OpenAI `parameters` are the MCP `inputSchema` (already a
  JSON-Schema object, so it maps directly; the JSON-Schema bookkeeping such as
  `$schema`/`type` is dropped).
- The tool registry build (`ToolRegistryBuilder`) asks the run's
  `Mcp::Manager#load` to require the gem lazily, connect each declared server
  (or register a stored tool set - see below), and register each tool. A tool whose
  name collides with a built-in is skipped (the built-in wins) and reported. A
  server that fails to start degrades to a status note rather than crashing the
  run - the connect rescue names `LoadError` beside `StandardError`, because a
  missing lazy gem dependency of the mcp gem raises one.
- `TurnEngine#mcp_status_notes` records what startup had to report (a connected
  server's tool count, a failed start, a name collision). The CLI prints each in
  the startup banner, so a run never silently pretends its MCP tools are
  available.
- `TurnEngineFactory#close_mcp` closes every connection the run opened, through
  the run's one shared manager; the CLI calls it on shutdown. A `TurnEngine`
  keeps a thin `close_mcp` delegator to the same manager.

### MCP and multi-job runs (issue #548, DECIDED)

When a run gains a second job TurnEngine, the MCP machinery does **not** multiply: a
run owns exactly one `Mcp::Manager`, shared into every job TurnEngine, which loads
from it into its own per-kind `ToolRegistry` (a sub-agent's restricted manifest
may admit fewer tools than the main job's). Building a manager per TurnEngine would
re-spawn every declared server per job and leak the non-foreground ones
(only the run owner closes them). **Concurrent `tools/call` on one live connection is
guarded by a per-server connection pool** (size 1 now, expandable): a tool call
borrows the server's connection from its pool and always returns it, so a call to a
busy server waits and a call to a different server does not. This is needed because
the gem's stdio transport matches responses by reading a single shared pipe (not
multiplexed); its HTTP transport issues an independent request per call, so a
size-1 pool on it just serializes calls harmlessly. Decision and full rationale:
`doc/session_layers_design.md` ("MCP when a run has several jobs").
**Implemented:** every connected server has a size-1
`Mcp::ConnectionPool` in `Mcp::Manager` (`@pools`), `ToolAdapter#execute`
borrows through it, and `Manager#close` closes the pools.
**Sharing (issue #687, implemented):** the run owner - `TurnEngineFactory` -
builds ONE `Mcp::Manager` and shares it with every job `TurnEngine`.
`Manager#load` is idempotent per server: an already-reached server registers
from its stored `tools/list` answer and the same pool, a failed server stays
failed. The connect cost is paid once per run.

### Which job kinds get MCP, and connecting cost (issues #652, #687)

The manifest decides per kind which servers are
worth connecting at all: `ToolRegistryBuilder` connects only the servers whose
namespace the kind's `config/tool_manifests.yml` patterns admit. A server's tools are
`"<server>.<tool>"`, so a kind whose patterns admit no MCP namespace would have
every MCP tool filtered out by the manifest anyway, and connecting it would be
pure waste. `ToolManifest.admits_namespace?` answers that question from the
manifest, and the builder filters `mcp_servers:` through it before `load`.

Since #687 sub-agents INHERIT the run's MCP tool set: the shipped `sub_agent`
manifest carries the reserved `"mcp:*"` token (`ToolManifest::MCP_TOKEN`),
which admits every tool of every connected server - server names come from the
config, so no pattern list can name them one by one. `names_for` resolves the
token against the MCP tool names the builder hands in (the manager's per-server
`tool_names`), and `admits_namespace?` reads it as "any server", so a sub-agent
loads every declared server through the shared manager exactly like the main
job - from the stored `tools/list` answer, not a new connection, whenever an
earlier registry already connected it. A kind that should get ONE specific
server instead names its namespace (`- blender.*`); `!mcp:*` negates the token.

The connecting-cost half of #652 still holds: a server connects on the FIRST
registry that admits it (a subprocess spawn + handshake, `READ_TIMEOUT` 30 s on
stdio), so a run with N sub-agents pays at most one spawn per server.

This is why availability lives in the manifest, not in code: there is no special
"is this kind allowed MCP" predicate. A tool (MCP or built-in) is available to a kind
under one uniform rule - the kind's pattern list admits it - and the pattern list also
now supports wildcards (`file.*`, a `"*"` catch-all), `!negation`, and the
`mcp:*` token, so a kind can say
`- blender.*` to grant one server, or `full` with `- "!shell.run"` to grant
everything-but. Granting a server by namespace also means the manager records/notes
only the servers actually connected for that kind.

Note the report/persistence half is unaffected: `mcp_connected` is saved system-wide
from the FOREGROUND harness (a full kind, so it connects every configured server),
and a sub-agent's own session never carried that key, so sub-agents loading the
run's MCP tools produces no spurious resume-comparison warnings.

## Reporting and session persistence (issue #405)

`Mcp::Manager` keeps one `ServerState` per **declared** server (name, transport,
target, connected, tool names, error) in addition to the notes, so the MCP
outcome of a run is queryable after startup rather than only being printed once.

- **`/mcp`** (`Commands::McpCommand`) is a **report**, not a control: declared /
  connected counts, each server's transport and target, `DOWN` with its error
  label, the collision notes, and each connected server's tools with their
  registry descriptions. The tool set is **fixed for the run** - MCP tools reach
  the model through `tools_payload`, which #246 requires to be identical on every
  request - so there is no live enable/disable toggle to offer, and the command
  says so. With nothing configured it points at `mcp_servers:` and
  `examples/mcp/` instead of printing an empty list.
- **Persistence.** `SessionManager#save_session` writes `data[:mcp_connected]`
  = `Mcp::Manager#connected_summary`: only the servers THIS run **connected**,
  with the tool names they contributed. It is named `mcp_connected`, not
  `mcp_servers`: the config DECLARES servers and this records what one run
  reached - a session file must not read like a config override, and a resumed
  run's servers stay entirely config-driven. A server that never connected is
  not stored (it contributed no tools, so it says nothing about what the
  conversation had).
- **Resume comparison.** The run owner (`CLI#setup`) calls
  `Mcp::Manager#report_saved_session(resume_data[:mcp_connected])` ONCE, after
  every saved job's TurnEngine is rebuilt (#687 moved it out of
  `TurnEngine#apply_resume_state`, where every job reported its own copy). Three
  states are stated out loud, in the startup banner next to the
  run's own MCP lines: a saved server this run's config does not declare; one it
  declares but could not reach; and, for a connected server, the saved tool names
  it no longer lists. A session saved before #405 has no key at all, which reads
  as nothing to compare - not an error. The point is that a resumed run whose
  tool set is smaller than the one its own conversation used says so instead of
  quietly sending a shorter `tools_payload`.

## Consent

An MCP tool runs like a built-in tool - **no per-call dialog** - because the USER
declared the server in the config. The server is the trust boundary the user
chose - and with issue #402 that boundary is now something the user pointed at
with a URL, not only a program they can inspect on disk. Two consequences of a
remote server are worth naming:

- its `tools/list` answers with **arbitrary tool schemas** that go straight into
  `tools_payload`, and its `tools/call` answers with **arbitrary result text**
  that goes straight into the model chain (an image block never does: its bytes
  go to the blob store and the model gets their path - doc/mcp_images_design.md).
  Nothing validates either side.
- an MCP url is **not** a `web.fetch` host. The two consent axes stay separate:
  `web.fetch`'s `allowed_hosts.yml` grant and its address guards (loopback /
  private / link-local refusal) do NOT gate an MCP connection, and an MCP
  server's tools are not reached through `web.fetch`. A url the user wrote in
  `mcp_servers:` is the authorization for that one connection.

An MCP call is not a shell command, so the `shell.run` disaster denylist does
not apply to the call itself; nothing here weakens that denylist.

## Error handling

A server-returned error (which the gem raises as `MCP::Client::ServerError`) and
any transport failure both become an `"error: ..."` string out of
`ServerConnection#call_tool` - never a raise out of `execute`, so one bad server
cannot break the turn. `content_to_result` flattens a `tools/call` result: text
blocks are joined, a resource block is inlined or named by uri, an unknown block
is compacted to JSON, and `isError` answers with the server's own text. An IMAGE
block is decoded into a `ToolResult` instead of being collapsed to a label - it
is not this method's decision what the model is then given (issue #449,
doc/mcp_images_design.md).

## What MCP tools never touch

MCP tools go into `tools_payload` (the tool definitions sent with every request).
They are **never** written into `config/system_prompt.txt`.
