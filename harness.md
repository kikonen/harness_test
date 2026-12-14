# Project Rules - harness_test

## Self-Awareness: You Are Editing Your Own Harness

You are operating **inside** this harness and editing **its own source code**.
Keep this in mind:

- Changes you make to `lib/*.rb` or `lib/tools/*.rb` affect the very tool
  environment you are running in. Be extra careful: a syntax error or a
  broken tool can break the session you are currently in.
- After modifying harness code, prefer to verify the change is complete and
  consistent (re-read the file, check that referenced methods exist) before
  declaring the task done.
- After a merge lands on `master` and changes the harness code this session
  runs on (its own tools, loop, or prompts), call `harness.restart`: it ends
  the run through the normal save path and `bin/harness` re-enters the same
  session on the new code. A long-lived session otherwise keeps running the
  classes it booted with, no matter what master moved to.
- If you change a tool's behavior (e.g. its parameters, return format, or
  error messages), also update the system prompt (`config/system_prompt.txt`)
  and/or the tool's own description so the LLM (you, in future sessions)
  sees the accurate contract.
- If you add or change a slash command, register it in
  `CommandHandler::COMMANDS` AND declare its `HELP` entry in the command class
  - `/help` is generated from the registry, and README's table is checked against
  it (`doc/command_help_design.md`). CLI flag changes stay in sync with `lib/cli.rb`.
- Scratch files go under `tmp/`, never in the project root - and under their
  OWN subdir named for the issue they belong to: `tmp/scratch/<issue>/`, or
  `tmp/keep/<issue>/` for a measurement an OPEN issue still quotes that cannot
  be committed (a real repo clone, a large dump). `tmp/` is gitignored, so
  anything kept there is local to one machine and lost to the next session.
  Evidence an issue must be able to rely on ELSEWHERE goes in the tracked
  `analysis/<issue>/` instead: a `repro.rb` / `measure.sh` that runs from a
  fresh clone (no local state, no scratch paths). Loose files in `tmp/` itself
  become unattributable clutter. `local/` is the owner's space (never write,
  never delete); `tmp/.gitkeep` stays.

## Code Style

- `.rubocop.yml` enforces the mechanical house rules (indentation, continuation
  shape, line length, frozen_string_literal, quotes, parens) - `bundle exec
  rubocop`, also in CI; rationale: `doc/rubocop_style.md`. Do not restate here.
- A trailing `if` / `unless` carries ONE condition - `foo(a, b, c) unless conda
  && condb && condc` is unreadable - no cop checks it, review judgement.
- Preserve existing formatting and style when editing - do not reformat
  untouched code.
- write code, not comments. Add one only to explain a non-obvious "why", max one line.
- Don't touch existing comments unless the code they describe changed.
- A change that only edits comments is not progress. Fix the logic.
- No issue/ticket numbers in comments.
- Design documentation lives in `doc/<topic>.md`, not in a source-file header.
  A long file-level header (prose explaining a subsystem's architecture,
  protocol or ownership rules) moves to `doc/`; the source keeps at most a
  3-line header naming the invariant and pointing at the doc. Docs hold the
  rationale a reader needs BEFORE reading the code; One topic per file,
  and a version-sensitive doc names the version it was verified against.
- Prefer small, focused methods; keep classes cohesive.
- Lines should be at maximum 90 characters long.
- Ruby and other text files must retain trailing newline in the end
- AVOID using "—" emdash use normal dash "-" instead

## Conventions

- All harness state (sessions, log, history) lives in `.harness/` inside
  the working directory - never scatter state files in the project root.
- Config (issue #260): the user home (`~/.config/harness/config.yml`) is the
  default config location; `.harness/config.yml` in the working directory is
  a per-project override, and the lookup order is `-c` > `$HARNESS_CONFIG` >
  working-dir `.harness/config.yml` > user home. There is no installation-dir
  tier - `$HARNESS_CONFIG` / `-c` covers that case.
- Sensitive files/dirs (`.env*`, `.git/`, `.harness/`) are blocked from LLM
  access - do not try to work around this. Two measured exemptions: a nested one
  inside a scratch zone (`tmp/scratch/<n>/`, `tmp/keep/<n>/`) -
  `doc/sensitive_paths_design.md`; and `.harness/skills/`, grantable because a skill
  is repo content the owner keeps. A `.env*` name stays blocked everywhere.
- A skill body is never in the system prompt: names + one-line descriptions only,
  body on demand (`skills.read`, `/skills <name>`) - `doc/skills_design.md`.
  The same rule holds for a memory (`memory.read`, `/memory <name>`) -
  `doc/memory_design.md`.
- A memory (issue #10) is a short durable note the model saves with `memory.add`:
  it names a note NAME, never a path, so it needs no grant; `.harness/memories/`
  itself stays blocked to the file tools. The store holds over sessions.
- Access modes (read / write / delete) are tracked separately: a write grant
  implies read, but neither read nor write implies delete.
- Destructive operations (file delete, dir delete) require a DELETE grant
  from the tool layer - do not bypass it, and never reach the same result
  through a shell command instead. `dir.delete` takes a whole tree (the tree
  is validated up front, one grant covers it, every removed path is logged);
  `rm -rf` through `run.command` is therefore never needed and logs only the
  command string, not what it removed.
- Consent code: new code must never weaken the disaster denylist
  (`CommandAllowlist.disaster?`) - a well-known disaster keeps the consent
  dialog in EVERY posture with no "Always allow" option - and anything that
  auto-approves a command without a dialog must print a status line AND log
  it to harness.log.
- Consent state is user-side harness state, never conversation state: it is
  never injected into the conversation chain.
- Two consent systems exist and neither one authorizes the other (issue #33):
  the SHELL one (postures + `allowed_commands.yml` prefixes, `run.command`) and
  the NETWORK one (`web.fetch`, `allowed_hosts.yml`, `web_fetch_allow_private`).
  A grant for a host says only that the host may be ASKED for - it never widens
  what the fetch may do to the address it resolves to, and no fetch rule
  (scheme, address guard, redirect re-check, byte cap) is grantable or
  model-settable. Rationale: `doc/web_fetch_design.md`.
- Line endings: the harness normalizes to LF for LLM-facing operations
  (read, search, patch matching) but a file's own style is read from its BYTES
  (a text-mode read erases it) and preserved on write: `doc/file_editing_design.md`.
- Encoding: text from OUTSIDE the process (shell output, file reads,
  model-supplied tool arguments, git output, LLM bodies) is normalized once at
  each read boundary by `TextNormalizer`, which always returns valid UTF-8.
  Never `#encode` from a BINARY tag yourself - a BINARY tag is a byte
  container. Rationale and return rules: `doc/encoding_design.md`.
- Spec layout: tests live under `spec/` mirroring the tree they test -
  e.g. `lib/ui/dialog.rb` is tested by `spec/lib/ui/dialog_spec.rb`, and tools
  in `lib/tools/` are tested in `spec/lib/tools/` (e.g.
  `lib/tools/file_read_tool.rb` ->
  `spec/lib/tools/file_read_tool_spec.rb`). Do NOT drop spec files into
  the `spec/` root, or at a level shallower than where they belong; only
  shared helpers (like `spec/spec_helper.rb`) belong in the `spec/` root.
  One spec file per class: each class gets its own `<name>_spec.rb`
  (e.g. `FileReadTool` in `file_read_tool_spec.rb`). Do NOT bundle
  tests for multiple classes into a single "catch-all" spec file.
- Test runs (issue #396): the WHOLE suite through `bin/rspec` with no arguments -
  it runs across processes and prints the compact progress format when piped.
  One file or one example goes through `bin/rspec <file> [-e "name"]` - plain
  serial rspec exactly as typed: faster for a single file, and the only mode
  that treats `-e` as rspec's (the gem claims `-e` as its own `--execute`).
  `PARALLEL=false bin/rspec` is the whole suite serially (what to reach for
  when a parallel run must be reproduced). A spec that inspects machine-wide
  state (a shared temp dir, a global ENV) must isolate it - it now runs
  beside other processes. Numbers per machine:
  `doc/dev_environment.md`.

## PR Workflow

- Never commit directly to `master`. Always create a feature/fix branch
  first, commit there, open a PR, and merge with rebase. Committing on
  `master` and re-branched afterwards is an ugly habit and risks pushing
  unreviewed changes straight to `master`.
- If work was already committed to `master` by mistake, it must be moved off:
  reset `master` back and rebase the branch onto it. Ask before rewriting
  any history that may have been pushed.
- When merging a pull request, use **rebase** (`gh pr merge --rebase`)
  so commits land on `master` as a clean linear history - no merge
  commits. Only fall back to a regular merge if the rebase fails
  (e.g. conflicts) and say so explicitly.
- BEFORE merging, bring the branch up to date IN THE WORKTREE: fetch, then
  rebase it onto the current `origin/master` (`git rebase origin/master`).
  A GitHub rebase-merge only proves the commits apply cleanly TEXTUALLY;
  if `master` moved since the branch was cut, interacting changes can be a
  semantic conflict - no textual conflict, broken code and/or tests on
  `master`. After the worktree rebase, re-run the FULL suite (`bin/rspec`)
  on that merged shape: what you test must be what lands on `master`.
- Do NOT merge a PR automatically. Open the PR, then stop and let the
  user test the changes first - merge only after the user explicitly
  says to.
- The PR body should state that it will be merged with rebase.
- After a merge, delete the local feature branch (the remote ref is already
  removed by GitHub on merge, so `git fetch --prune` clears the stale
  `remotes/origin/...`). No dialog needed - this is the standing habit.
  A rebase merge rewrites the commit so `git branch -d` refuses ("not fully
  merged"): confirm the content is identical to `master` first
  (`git diff <branch> master --stat` is empty), then force-delete.
- A rebase merge lands its rewritten commits on `origin/master`, so the
  main checkout silently falls behind and the next branch cut or session
  starts from a stale tip. As the LAST step of post-merge cleanup,
  fast-forward the main checkout's `master` to `origin/master`
  (`git -C <main-checkout> fetch --prune` then `merge --ff-only
  origin/master`; `bin/wt-update` does the same for the linked worktrees).
  Local `master` never diverges - merges happen on GitHub - so `--ff-only`
  cannot fail; if it does, local `master` carries commits of its own and
  that is investigated first, never force-pushed past.

## Worktrees: Working On and Testing Several PRs At Once

- Do NOT switch branches in the main checkout to start work on, or to test,
  another PR: that swaps the harness's working context, so only one branch is
  "active" at a time and a live session sees its files change under it. Use a
  `git worktree` instead - a second full checkout sharing the one object store,
  so several PR branches sit on disk at once and are worked on independently.
  Keep the main checkout on `master` (or the branch you are actively editing).
- Starting work: `bin/wt-add <branch>` fetches, then checks the branch out into
  `.worktrees/<slug>` (creating it off origin's default when it does not yet
  exist), and you do the work there - never by switching the main checkout.
  `bin/wt-add <PR-number>` checks an existing PR's branch into
  `.worktrees/pr-<N>` to inspect it or run its tests.
- A worktree is only coherent if every call is scoped to it. The session's
  declared `working_dir` (and where the session is saved) may be the main
  checkout while the branch you edit lives in `.worktrees/<slug>`; the file
  tools, the bare `git.*` tools, and a bare `bin/rspec` then resolve against
  `master`, not your branch, and can silently test or edit the wrong tree.
  Cleanest: root the session AT the worktree (its seeded `.harness/` makes that
  work), so `working_dir`, grants, and the command CWD all agree. Otherwise
  prefix every file path with `.worktrees/<slug>/` and `cd` into it (or
  `git -C <path>`) for every shell/git command.
- The helpers keep each worktree under `.worktrees/` inside the repo root
  (gitignored), and seed the gitignored setup a fresh checkout does not inherit
  (`.env`, `.harness/{sandbox,config.yml,allowed_commands.yml,
  allowed_hosts.yml}`; `local/` opt-in via `WT_LINK_LOCAL=1`) and run
  `bundle check/install`. In a worktree `bin/rspec` uses that worktree's own
  `Gemfile.lock` (the shared gemset usually satisfies it, so bundle is a no-op).
  Helpers: `wt-add` (above), `wt-list [id|glob]` (path, branch and a brief
  status per worktree - uncommitted counts, ahead/behind, plus `--pr` for the
  PR state; an id or glob argument scopes the list), `wt-remove [--force]
  <path|branch|PR-number|dir>` (refuses the main checkout), and `wt-update`
  (fetch + fast-forward each linked worktree).
- Cleanup: KEEP a worktree until its PR is MERGED. A worktree holding active
  work must stay on disk so the change stays testable - do NOT `bin/wt-remove`
  it just because the PR is open. Remove it only in the post-merge cleanup,
  together with deleting the merged local branch (see PR Workflow above).
- The one exception: a worktree made ONLY to inspect or run someone ELSE'S
  already-open PR is throwaway - `bin/wt-remove` it once its tests have run.
