# Session contexts: the isolation unit for multi-session runs (#776)

Design notes for the "multi session" concept: a process hosts N isolated
session contexts instead of assuming one, so ACP-style clients can run several
conversations without mangling each other. The normal CLI builds or resumes
exactly one context, so interactive behaviour is unchanged. Planning first
(#776 owner): the vocabulary and the split land before the code.

Cross-refs: #776 (this), #762 (the ACP half, subsumed), #548 (the
harness-session / run-session split and the log layout), #756 (ACP support),
#687 (one MCP manager per run), #555 (logs outside sessions/), #276 (identity).

## The problem

Two things wear the name "session" at once, and the code never says which:

1. Five classes named `Session*` span two layers (the map below), and the
   user-facing surface (/session, /sessions, sessions.search, --resume, the
   session.json / sessions/<id>/ layout) reuses the word again.
2. The ACP layer speaks of "sessions" in the protocol sense (session/new,
   session/prompt) while its harness side means run sessions - and one process
   runs ONE context for all of them: every ACP session lands as a job on the
   shared JobRegistry / FileList / Mcp::Manager, and one `@turn_lock`
   serializes every turn because the registry inbox is a single queue.

A reader meeting any "session" has to stop and work out which one is meant.
The fix is a fixed vocabulary, plus an architecture where each isolated unit
has its own name.

## Vocabulary

- **session context** - the isolated unit: its own session_id, log file,
  JobRegistry (own inbox), FileList (own grants), Mcp::Manager, history and
  save target. The CLI builds or resumes exactly one; ACP builds one per ACP
  session (D1, decided).
- **ACP session** - a wire-level session (session/new, session/prompt, ...),
  a protocol term fixed by the ACP spec. Harness code says "ACP session" when
  it means this, never bare "session".
- **conversation** (chain) - a job's message chain: the `Session` class and
  its per-job messages.json / session.json.
- **process** / **global** - what outlives any one context: config, workdir,
  content store, the memory and plan stores (workdir-scoped), the process log.

Rule: at process/global level the word "session" does not appear; every use of
"session" in code, comments and docs resolves to one of the terms above.

### The word "harness"

The project name doubles as a class name, so "harness" carries at least five
senses: the whole system; the `Harness` class (ONE per job - the turn engine
and its conversation, doc/harness_job_design.md); the `.harness/` state dir;
`harness.log`; derived names (HarnessError, HarnessFactory, add_harness_job).

In discussion "the Harness class" and "the harness" must be told apart;
until the rename lands the rule: say "the Harness class" for lib/harness.rb.

The rename is decided (owner): it lands as its own isolated slice of this
wave, tracked in #791 - a big mechanical diff that must not run concurrently
with other code PRs (merge-mess risk), so its window is after the open PRs
merge and before the later increments build on renamed code. `harness.log`
is part of it: the per-run log is a SESSION (context) log, not a log of the
harness. bin/harness and .harness/ stay out: they belong to #7 (name for
harness).

## What a session context owns

| piece | today | under contexts |
|---|---|---|
| identity | SessionLocator.resolve_id, one per process | one per context |
| log | .harness/logs/<id>-harness.log | per context; #791 drops "-harness" |
| JobRegistry | one per process | one per context |
| FileList (grants) | one per process | one per context |
| Mcp::Manager | one per run (#687) | one per context (D2) |
| HistoryManager | keyed by session id | per context |
| save target | sessions/<id>/ via SystemSaver | per context |
| SystemSettings | process-wide | process-wide (global) |

## The map: what each "session" name means today

| name | layer | meaning |
|---|---|---|
| Session (session.rb) | conversation | a job's message chain + its state |
| SessionFileCache | conversation | per-chain digest cache |
| SessionManager | straddles | prompt flow, compaction, persistence |
| SessionLocator | context | identity + where a context lives |
| SessionLogger | context | the context's log file |
| /session /sessions /session-clear | user surface | the saved run (context) |
| sessions.search | user surface | saved contexts in the workdir |
| session/new, session/load, session/prompt | ACP wire | an ACP session (protocol term) |
| "later session" (memories, plans) | prose | a future run - avoid the word |

Class renames are deferred (D4): the architecture moves first; the map above
is the vocabulary until a rename slice says otherwise.

## Logging: process log vs context log

#548 decided "one system-wide harness.log" because one registry queue gives a
total order. Under contexts each context has its OWN queue, so the order
survives per context and the decision is amended:

- **process log** (new, global): lines not attributable to one context -
  process start/exit, ACP connection lifecycle, wire errors, MCP subprocess
  supervision, config resolution. The name carries no "session" (D3), e.g.
  .harness/logs/process.log.
- **context log**: SessionLogger as today, one file per context id
  (.harness/logs/<id>-harness.log, renamed by #791: a session log), one
  Logger object per path (#548).
- Once a process runs more than one context, a line that names a job also
  names its context (stamp rule).

## ACP mapping (D1: one context per ACP session)

A connection is transport; each session/new gets its own context:

- Bridge#open_session / #session_for builds a SessionContext (own registry,
  file list, MCP manager, history, log, saved id) instead of jobs on the
  shared one; the job stays lazy until the first prompt.
- `@turn_lock` goes away: each context's inbox serves its own turn, so
  sessions no longer serialize behind one lock.
- Job ids are context-scoped: each context's JobRegistry numbers
  independently from 0, and job #0 is always that context's primary job -
  ids never cross contexts. Lines that name a job (logs, user-facing) also
  name its context.
- The ACP-named cwd is honored per context (its own FileList + grants); the
  current warn-and-run-in-workdir limit goes away.
- Each context saves under its own sessions/<id>; /sessions and --resume are
  workdir-level tools and see all of them. Restart/relaunch stays
  process-level and re-enters one context id.

## Adjustment for PR #790 (session/load)

PR #790 (open, closes #768) adds the restore path a restarted client needs:
`session/load` answers it, `Acp::SessionStore` writes the durable mapping
(`.harness/sessions/<run id>/acp.json`: ACP sessionId -> job id, newest match
across runs wins), `Bridge#load_session` rebuilds the job WITH its resume
data, and `Acp::Replay` turns the saved chain into session/update entries.

Under D1 the indirection collapses rather than compounds:

- The context's identity can BE the ACP sessionId: `Acp::Agent` mints it at
  session/new (`SecureRandom.uuid` in lib/acp/agent.rb) and the saved-session
  id is the same shape, so session/load = "restore the context this id names".
- SessionStore's glob-every-run + newest-mtime lookup becomes a direct
  sessions/<acp sessionId>/ read; acp.json is not needed for new sessions,
  and the "every restart maps the id into a fresh run dir" churn disappears -
  a restart resumes the SAME id.
- Acp::Replay survives unchanged: it translates a saved chain, not a run
  layout.
- #790's limit "only the session's own job is restored" carries over as-is:
  a context IS the session's own scope.

## Increments

1. INC 0 - this document (vocabulary + split, no code).
2. INC 1 - process log vs context log: the global logger, the ACP lifecycle
   lines move onto it, the #548 log section is amended; the per-context log
   file naming is #791's (a session log, not "harness.log").
3. INC 2 - SessionContext object: the CLI's context build moves into it; the
   CLI builds/resumes exactly one; behaviour identical.
4. INC 3 - ACP multi-context (#762 proper): a context per ACP session,
   per-context turn handling, session/load restoring a context by its
   ACP id (#790), multi-session specs.
5. INC 4 (future, unplanned) - UI split: console ACP client, ACP-only
   frontend, harness exposes the protocol only.

## Decisions

- D1 (DECIDED, #776): one context per ACP SESSION, not per connection -
  finest isolation; a connection is transport.
- D2 (default): per-context Mcp::Manager first; a shared process pool only if
  subprocess cost bites.
- D3 (default): global names carry no "session" (process.log); the context
  class is SessionContext - the owner's term.
- D4 (default): the five Session* class renames are deferred; this doc maps
  them until a rename slice lands.
- D5: this plan subsumes #762 (closed as superseded on the owner's word);
  #776 is the umbrella.
- D6 (decided): the "harness" rename (Harness class, derived names, log file
  naming) is #791 - an isolated slice of this wave; bin/harness and
  .harness/ stay with #7 (app naming).

## Open

- Memory/plan stores are workdir-scoped and shared across contexts - confirm.
- A resumed context keeps its id (today's --resume behaviour) - unchanged by
  this plan.
- Compatibility with runs saved under #790's scheme (acp.json mapping in a
  minted run dir): a read-only fallback on session/load, or unsupported?
