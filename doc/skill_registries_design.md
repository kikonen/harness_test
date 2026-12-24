# Skill registries: shared, fetched, updatable skills (proposal, issue #696)

**Status: proposal, not implemented.** No part of this exists in `lib/`. The harness
baseline cited below is master `c96e7f2` (2026-12-14, ruby 4.0.7, git 2.56.0), and the
external facts in "The ecosystem" were read from the sources named there on that date.
The file exists to be argued with, and to keep one decision from being re-derived in
every session that touches #696.

---

## The baseline this has to fit

Skills today are one directory inside the project, and that is the whole design
(`doc/skills_design.md`):

- `Skills.new(workdir)` resolves one root, `SensitiveFiles::SKILLS_DIR` =
  `.harness/skills` (`lib/sensitive_files.rb:27`), built in exactly two places:
  `lib/tool_registry_builder.rb:165` and `lib/commands/skills_command.rb:21`.
- Two shapes: `<name>/SKILL.md` and `<name>.md` (`Skills#shapes`, `Skills#path_for`).
- Front matter is read for two keys only, `name` and `description` (`Skills#skill_at`);
  anything else in the YAML is ignored.
- A name is ONE path segment (`Skills#normalize_name`) and the resolved path is
  re-checked against the root (`#inside?`). That rule is what stops `skills.read`
  becoming a general file reader.
- `skills.read` needs no grant (harness-owned instruction content), writing a skill
  goes through the normal file tools, and `.harness/skills` is the one grantable part
  of `.harness/`.
- There is NO install, download, update or search-anywhere path, and no user-home
  tier - `doc/skills_design.md` lists both under "Deliberately not built".

So the pieces #696 needs (fetch, shared store, update, search) are all new, and the
one thing that must NOT change is the invariant the current design is built on: **a
skill body is never in the system prompt; only the index reaches the model.**

## How #696's five bullets map

| #696 asks for | Section |
|---|---|
| definition of skill registry | 1 |
| store it so it is shared over all instances | 2 |
| logic to fetch skill data | 3 |
| updating them | 4 |
| searching | 5 |

Trust and consent get their own section (6) because fetching is what breaks the
assumption the current no-grant read rests on.

## 1. What a registry is (and which one this is)

"Skill registry" covers three different things in the wild, and picking a definition
means picking which one the harness is a *client* of. Measured on 2026-12-14:

**a. A format, not a registry.** The Agent Skills standard
(https://agentskills.io/specification.md) defines a skill as a directory with
`SKILL.md`, front matter `name` (required, <= 64 chars, `a-z0-9-`, must equal the
directory name) and `description` (required, <= 1024 chars), plus optional `license`,
`compatibility` (<= 500), `metadata` (string map, e.g. `author`, `version`) and the
experimental `allowed-tools`; optional `scripts/`, `references/`, `assets/`; and
progressive disclosure in three stages (metadata ~100 tokens, body < 5000 tokens,
resources on demand). This is the same three-stage loading the harness already
implements by accident of `skills.list` / `skills.read`.

**b. A discovery endpoint a publisher owns.** A host can publish
`/.well-known/agent-skills/index.json`. Fetched live from `vercel.com`:

```json
{"$schema":"https://schemas.agentskills.io/discovery/0.2.0/schema.json",
 "skills":[{"name":"deploy-to-vercel","description":"...",
            "type":"skill-md",
            "url":"https://github.com/.../deploy-to-vercel.md",
            "digest":"sha256:418ca2a6..."}]}
```

`type` is `skill-md` (one file) or `archive` (`.tar.gz`), `url` is a versioned asset
URL, and every entry carries a `sha256:` digest. Note the `$schema` host
`schemas.agentskills.io` did **not resolve** when checked, so the schema cannot be
validated against today - the published index is the only usable reference.

**c. A curated catalog with its own policy.** Two exist:

- **skills.sh** (registry site + the `skills` CLI, `vercel-labs/skills`). Sources:
  `owner/repo`, full GitHub/GitLab/Azure URLs, any git URL, a `tree/main/...` path to
  one skill, `./local/path`, a host publishing the well-known index, direct
  `SKILL.md`/archive download URLs, npm packages. It keeps `skills-lock.json`
  (committed) with a `commit` SHA per git source and a `computedHash` content digest
  (SHA-256 over `path\0len\0content`, CRLF folded to LF, files sorted by UTF-8 path
  bytes, excluding `metadata.json`, `.git`, `__pycache__`), and `skills install`
  restores THAT commit rather than the branch tip. Commands: `find`, `list`, `check`,
  `update`, `remove`, `install`, `sync`, `use` (one-off, no install). Project scope
  installs to `./<agent>/skills/`, `-g` to `~/<agent>/skills/`. Caps: 10 MiB download,
  25 MiB extracted, 1000 files. It also runs security audits per skill and offers
  `--bypass-audit`.
- **Claude Code plugin marketplaces**: `.claude-plugin/marketplace.json` with
  `name` / `owner` / `plugins[]`, each entry `{name, source, description, version,
  category, tags}`. Source kinds: relative path, `github`, `url` (any git),
  `git-subdir` (sparse checkout), `npm`, `archive` (`sha256`), `command`. Pinning by
  `ref`/`sha`; maintenance fields `renames` (old name -> new name or `null`) and
  `forceRemoveDeletedPlugins`; org policy via `extraKnownMarketplaces` /
  `strictKnownMarketplaces` / `blockedMarketplaces`, plus a long list of reserved and
  look-alike-refused marketplace names.

**Decision.** A skill registry is **(b) or (c) as seen from a client**: a named source
that publishes a *catalog* (a well-known index, a marketplace manifest, or the `skills/`
tree of a git repository) whose entries name a skill and point at a fetchable payload
with a digest. The harness defines **no index format of its own**; the Agent Skills
format (a) is what it stores and reads. That choice is what makes the feature worth
having at all: `anthropics/skills`, `vercel-labs/agent-skills` and any private team repo
become usable without anyone writing an adapter.

## 2. Storage: shared over every instance

#696's constraint is right - `.harness/` is per-project, and the current
`.gitignore` shape (`.harness/*` + `!.harness/skills/`, measured in
`doc/skills_design.md`) cannot carry a shared cache. Split the storage by *lifetime*,
in three places:

| Where | Holds | Committed? |
|---|---|---|
| `~/.local/share/harness/skills/<registry>/<name>/` | the fetched, verified payload (the one canonical copy) | no |
| `~/.local/share/harness/skills/<registry>.lock.yml` | per-registry pin: source URL, `ref`, `commit`, catalog digest, `installed_at` | no |
| `<repo>/skills.lock.yml` (repo root) | which registry skills THIS project enables, with the pinned `commit` + `digest` | yes |

Why these three:

- **Home, not home-config.** `HOME_CONFIG_DIR` is `.config/harness` and the home tier
  resolves exactly one file in it, `config.yml` (`lib/harness_config.rb:22`,
  `home_config_path` at `:27`). A downloaded tree of third-party files is data, not
  configuration, and putting it in the config directory would make "delete my harness
  config" a data-destroying act.
  `.local/share` is also the thing to override on Windows via `XDG_DATA_HOME` /
  a `data_home` config key, resolved per call the way `home_config_path` is, so specs
  can stub it.
- **One canonical copy per skill, not one per project.** This is what makes the store
  "shared over all instances": N checkouts of 5 projects enable the same 20 skills and
  pay 20 downloads, not 100. It is also what makes an update one act instead of N.
- **A committed lock at the repo root.** The lock is the part that must be shared with
  the *team*, and it cannot live in `.harness/` without re-opening the gitignore
  problem measured in `doc/skills_design.md`. A root-level `skills.lock.yml` sits next
  to `Gemfile.lock` and follows a shape this repo already accepts.
- **The lock pins, the store caches.** If the lock names `commit` + `digest`, a fresh
  clone of the project can restore exactly the skills the team reviewed, on any
  machine - which is the second half of "shared".

Not proposed: symlinking the store into `.harness/skills`. It would make the live root
depend on files outside the workdir that the file tools cannot reach or grant, and it
turns `dir.delete` of a project into a decision about a home directory.

## 3. Fetching

Two steps always: **stage, verify, then move into place.** Nothing is ever fetched
straight into the live root.

- **Source kinds**, in the order the code should try them: `owner/repo` (GitHub
  shorthand), any git URL, a host publishing the well-known index, `./local/path`.
  The first three cover the public ecosystems; a local path covers a team that has not
  published anything yet.
- **Two transports, both already built and already gated.** HTTP goes through
  `WebFetcher` (`lib/web_fetcher.rb`) and its rules are not negotiable and not
  duplicated: scheme check, address guard before connect (`http.ipaddr =`), redirect
  re-validation per hop, byte cap on the accumulated body. Grants come from
  `WebHostAllowlist` - one exact host, never a suffix. Git goes through `GitRunner`
  (`lib/git_runner.rb`, `Open3.capture3` with `GIT_PAGER=cat` and
  `GIT_TERMINAL_PROMPT=0`). `GIT_TERMINAL_PROMPT=0` is load-bearing here: a private
  registry must fail fast, not park a credential prompt in a worker thread.
- **Pin before you trust.** Resolve the catalog once, record for each installed skill:
  registry name, source URL, `commit` SHA, entry `digest`, `installed_at`, and the
  `name` as published (so a rename can be reported). Install fetches the recorded
  `commit`, never the branch tip - the same rule skills.sh settled on for restore.
- **Verify the digest, then validate the shape.** Recompute `sha256` over the payload
  and compare with the index; then run the format check the spec states: front matter
  parses, `name` present and matching the directory name and the `a-z0-9-` / length
  rules, `description` non-empty. An entry that fails is reported and NOT installed; a
  partially-installed skill is worse than a missing one.
- **Caps, named as harness constants.** Mirror the ecosystem numbers rather than
  inventing them: 10 MiB per download, 25 MiB extracted, 1000 files, plus a refuse on
  `..` in archive members and on absolute paths. `WebFetcher`'s cap covers the
  transfer; the extracted cap has to be the fetcher's own.
- **`scripts/` is fetched but never implicitly run.** The harness has no skill-script
  execution semantics; a fetched skill can still *tell* the model to run
  `scripts/x.py`, and at that point `run.command` and the consent posture are the
  boundary, as they are for any instruction. What install must do is **report** that a
  skill carries `scripts/`, so the reviewer sees it before enabling it.
- **`allowed-tools` is read and ignored, with a warning.** The harness's consent model
  is per-call and posture-based; a fetched document pre-approving tools is exactly the
  thing that model exists to prevent, and this is the one place where following the
  spec would weaken the harness.

## 4. Updating

- **`check` is cheap, `update` is not.** `check` compares the pinned `commit` /
  catalog `digest` with what the source advertises now (`git ls-remote`, or the index
  digest) and reports per skill. `update` refetches, re-verifies, re-validates, and
  then swaps.
- **Never swap under a live session.** A turn that already read a skill body is
  following it; replacing files mid-turn makes the run and the report disagree.
  Updates land at the next `skills.read` (skills are read at call time today - there
  is no mtime watcher) or at the next run, and the UI says which is the case.
- **An entry that disappears is reported, not deleted.** A registry that drops a skill
  leaves an orphan in the store and a dangling key in the lock: report both and let the
  user prune. A registry that RENAMES is the common case (the marketplace `renames`
  map exists for exactly this), so the lock keeps the published name separately from
  the local name, and a rename is reported as a rename, not as delete + add.
- **A project lock can be behind on purpose.** `check` should distinguish "the store
  is older than the registry" from "this project enables a pin the team has not
  moved to"; only the second is a decision someone owes.

## 5. Searching

Two different searches, and only one of them is safe by default:

- **Index search (default).** Over the local index - name, description, tags, and the
  registry name - never over bodies, because loading bodies is the cost the whole
  design avoids. `skills.list` grows to show provenance:
  `frontend-design [skills.sh/anthropics] - Extracts...`. The one-line description cap
  (`DESC_MAX`, 120 today) probably needs to stop truncating registry entries, since
  spec descriptions run to 1024 chars and are the entire trigger signal.
- **Catalog search (opt-in).** A registry that offers a search endpoint (skills.sh does)
  can be queried, but only for a host the user put in the config or granted, and the
  result is a list of *candidates* - fetching a candidate is still an install, still a
  consent point. Crawling a catalog site is not implemented at all.
- **What is deliberately NOT built: auto-activation.** Matching a task against fetched
  descriptions and injecting the body is the obvious next step and the wrong one: it
  hands third-party text a route into the conversation that no one reviewed for that
  task. `skills.read` stays the only door, exactly as in `doc/skills_design.md`.

## 6. Trust: why fetching changes the read rule

Today `skills.read` needs no grant because the owner wrote the file: reviewed like
`harness.md`, and `.harness/skills` is deliberately grantable so the model can edit
its own procedures. A registry skill is the same *category* of content (instructions
the harness hands the model with no path the model controls) from an author the
harness has never vetted. The read rule survives only if the **install** is the
reviewed act:

- **Install is a dialog, read is free.** The dialog shows what a reviewer needs:
  registry + source URL, published name, description, `license`, size, file count,
  whether `scripts/` is present, and the digest. This is the same shape as the
  command-consent dialogs: a human decides once, at the moment risk is introduced.
  Requiring a dialog per read would train the user to click through it.
- **Provenance is visible in every listing, forever.** A model deciding between two
  skills should know one is the owner's and one came from a third-party catalog.
- **Host grants stay exact.** One host per grant, as `WebHostAllowlist` already does.
  A git fetch is a shell act and inherits the command posture, not a new one.
- **Names are an impersonation surface.** Claude Code reserves official names and
  refuses look-alikes (`claude.code.plugins` == `claude-code-plugins`). The harness
  cannot police names it did not pick, so the minimum is: never resolve a bare name to
  a registry skill when a project skill has it (section 7), always print
  `registry + source`, and refuse a published `name` that is not the spec's
  `a-z0-9-` shape.
- **Two registries, one name: refuse.** Install of a colliding name fails unless the
  user renames it (`--rename` in the ecosystem; the lock then keeps published-name and
  local-name apart, so updates still work).

## 7. Roots, precedence, collisions

Multi-root `Skills` is the enabler and the smallest honest change:

- `Skills.new` takes a list of roots instead of one workdir: project
  `.harness/skills`, then the project-locked registry skills, then the home store.
  `#shapes`, `#path_for`, `#inside?` become per-root; `#normalize_name` stays
  root-independent (it is the safety rule, not a layout rule).
- `#all` concatenates and marks the winner per name rather than silently dropping the
  loser, so a shadowed skill is visible: `code-review [project (shadows skills.sh/x)]`.
- Precedence is **most local wins**. A project overriding a third-party skill by its
  own file is the normal direction of that override, and it must not require
  uninstalling anything.
- `Skill` grows: `source` (registry name or `:project`) and, for fetched ones, the pin
  it came from. `path` already exists.

## 8. Config and command surface (sketch)

- A `skill_registries:` section in either config tier, normalized the way
  `mcp_servers` is (`lib/harness_config.rb:520`, with
  `ConfigScalar.require_http_url`), each entry `{name, url|repo, ref}` plus optional
  `enabled`. The home config carries the user's registries; a project can add or
  disable entries for itself.
- Commands: `/skills` (index, with provenance), `/skills search <q>`, `/skills
  install <registry>@<name>`, `/skills update [name]`, `/skills remove <name>`.
  Registering one means a `COMMANDS` entry + `HELP` in the class, and the README row
  the help spec checks.
- Tools: `skills.list` / `skills.read` keep their contracts (parameters, the
  unknown-name answer that names what exists). A `skills.search` tool is the only new
  one, and it is the index search - the remote search stays a command, because a
  remote query is a network act a human should be able to see.

## 9. Increments, in the order that pays

1. **Multi-root `Skills` + home tier + provenance in the index.** No network at all.
   It is the user-home tier `doc/skills_design.md` already defers, it is the whole
   abstraction test for registries, and it is useful on its own the day it lands.
2. **Local-path import + `skills.lock.yml`.** Round-trip without a network: verify a
   digest, stage, validate, install, lock, restore. Every later increment is a new
   source for step 2's pipeline.
3. **Git source (`owner/repo`, git URL) via `GitRunner`**, `commit` pin, digest
   verify, `check` / `update`.
4. **Well-known index discovery + index search.**
5. **Catalog-site search, prune of orphans, rename reporting.**

## Open questions #696 does not answer

- Does a fetched skill get enabled per project, or globally for the user? Both are
  easy to store; only one is honest about "this project depends on it" - and per-project
  enablement is what the committed lock implies.
- Who owns the store on a shared machine: per-user (one home dir, one store) is the
  obvious answer, but a team may want a checked-in path.
- Should the harness ever show a fetched skill's `compatibility` requirements and block
  install when they are unmet, or just print them? The field is free-form, so "block"
  cannot be reliable.
- Update policy: silent `check` at startup (a status line, no dialog) or explicit only?
- Whether `DESC_MAX` should stay 120 for registry entries at all, given the spec allows
  1024 and the description is the only trigger.
