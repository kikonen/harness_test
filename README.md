# LLM Harness

A small interactive AI coding harness in pure Ruby. Point it at any
OpenAI-compatible model server (Ollama, llama.cpp, vLLM, ...) and chat with
a model that can read, write, patch, search, list files, run git commands
and (with explicit per-run confirmation) execute shell commands - all
scoped to a working directory you choose.

## Features

- **Tool-calling loop** - the model iteratively calls tools until it
  produces a final answer, with loop detection that warns and then forces
  a stop.
- **Fine-grained access control** - by default the run starts with one
  standing grant on the working directory (issue #384), so files inside the
  project are read, written and deleted with no per-file dialog;
  `grant_workdir: false` brings the interactive per-path consent back (single
  file, directory direct children, or directory tree recursively). Read and write
  are separate (a write grant implies read) and delete is its own mode.
  Sensitive paths (`.env*`, `.git/`, `.harness/`) are always blocked, except a
  nested one inside a scratch zone (`tmp/scratch/<n>/`, `tmp/keep/<n>/`).
  `.harness/skills/` is the exception it is meant for: a skill is repo content
  the owner chose to keep (see **Project skills** below).
- **Shell execution with confirmation** - the `run.command` tool shows the
  full command before running it and requires an explicit "Allow" every
  single time, unless its prefix is already in the allowlist or the
  consent posture you picked accepts it: AUTO-APPROVE (a model "safe:"
  verdict, config `command_safety_auto_approve`) or YOLO (no consent at all, `/yolo`, issue #221). In
  EVERY posture a well-known disaster command (`rm -rf`, `sudo`,
  `git push -f`, `curl | sh`, `format C:`, ...) is refused auto-approval and
  always asks - the denylist is the floor under all three postures. The one
  exception is the owner's own config-only opt-in
  (`command_safety_auto_approve: denylist`, issue #389): a real "safe:" verdict
  may auto-approve such a match on the `run.command` path -
  `doc/denylist_safe_approve_design.md`.
- **Local shell mode** - a line starting with `!` runs a shell command
  directly, bypassing the model, with its own allowlist
  (`.harness/shell_commands.yml`) (issue #129); its own confirmation dialog
  can be turned off with the `bang_requires_confirmation: false` config key
  (issue #221).
- **Truncation is reported, not blamed on the model** - an answer the token
  budget cut off used to be indistinguishable from a bad one: the model was told
  only the tool's own validation text and retried the same shape. The server's
  finish reason now survives into the harness, which prints
  `warn:  response cut off by the token budget (iteration 3, 1024 completion
  tokens, limit 1024)` and tells a tool call that lost its arguments to re-send
  instead of calling it malformed (`doc/truncation_design.md`, issue #345).
- **Sessions** - the conversation plus the access list is auto-saved to
  `.harness/sessions/<id>/session.json` (its own directory, issue #207) at
  every prompt boundary (before each send and after each reply) and again on
  exit; resume any saved session later, or pick up the newest one with
  `--continue`. The model can search saved sessions by what they were ABOUT
  (`sessions.search`, issue #279) to answer "which session was I doing X in?",
  and `--delete-session <id>` removes one saved session's whole directory.
- **Per-session logs** - each session writes its request/tool log to its
  own directory, so concurrent sessions do not interleave (issue #113).
- **Multi-model config** - named model profiles in one YAML file, switch
  between them at runtime with `/model`.
- **Project rules** - a `harness.md` in the working directory is appended
  to the system prompt as project-specific rules (auto-reloaded when it
  changes).
- **Project skills** - a skill is a named markdown procedure the owner wrote down
  once, stored in `.harness/skills/`: either `<name>/SKILL.md` (when the skill
  ships with companion files) or a single `<name>.md`. Optional `---` front
  matter may carry `name:` and `description:`; without it the description is the
  file's first prose line. Skills are NOT injected into the system prompt: only
  names and one-line descriptions are reachable (`/skills`, `skills.list`), and a
  body is loaded on demand (`/skills <name>`, `skills.read(name)`), so defining
  many skills costs no context until one is used. `/help procedures` explains it.

  ```
  .harness/skills/changelog/SKILL.md
  ---
  name: changelog
  description: Regenerate CHANGELOG.md from the merged PR bodies
  ---
  ## Procedure ...
  ```

  A directory-shaped skill may ship companion files, and the changelog skill does:
  its step 7 runs `.harness/skills/changelog/verify.rb`, which checks the generated
  CHANGELOG.md against a merged-PR dataset (shape, append-only history, and the
  LAG - the newest merged PRs the file cannot bullet yet, tolerated and printed;
  `--strict` makes them fail). Design and measurements: `doc/changelog_generation.md`.

## Requirements

- Ruby >= 4.0 (see `.ruby-version`)
- An OpenAI-compatible chat completions server with tool calling

## Setup

```bash
cp -a _env .env            # env file (currently just points at the config)
bundle install
```

Which Ruby and git actually run where (CI, Windows, WSL2), and what their
differences mean for reading a test result: `doc/dev_environment.md`.

On first run, a config template is written to the user home config
(`~/.config/harness/config.yml`, issue #260). Edit it to set your model(s),
endpoint and token:

```yaml
models:
  - id: local                # profile identity: selection key (-m, saved sessions)
    # name: Local Qwen       # optional display label (defaults to the id)
    model: qwen2.5-coder:7b  # the model this endpoint is asked for (#572)
    url: http://localhost:11434/v1
    # token: sk-...            # literal bearer token (visible in the file), or
                               # token: ${OPENAI_TOKEN} to keep the secret in the
                               # ENV and out of the file (issue #422)
    num_ctx: 65536
    temperature: 0.6
    top_p: 0.95
    # vision: false            # true = THIS model can be sent tool-result images
                               # (issue #449); absent/false = images are files only
default_profile_id: local
compact:
  recent_messages: 6        # messages kept verbatim after /compact
  reserved_tokens: 8192     # absolute headroom (tokens) kept free before auto-compact
retry:
  count: 3                  # total attempts for transient errors
  delay: 2                  # base delay (s, exponential backoff)
```

Config lookup order (issue #260): `-c FILE` > `$HARNESS_CONFIG` >
`.harness/config.yml` (in the working directory, a per-project override) >
`~/.config/harness/config.yml` (the user home default). The first existing
file wins; there is no installation-dir tier because `$HARNESS_CONFIG` / `-c`
already covers that case. Every key is optional; missing values fall back to
built-in defaults.

Any `token:` in a model profile, and any `env:`/`headers:` **value** in an
`mcp_servers` entry, may be written as `${NAME}` (issue #422): the harness
replaces it with the value of the environment variable `NAME` at startup, so the
secret lives only in your environment and never in the config file - opening,
pasting or screen-capturing `config.yml` shows only `${NAME}`, never the secret.
A reference to an unset variable is a startup error naming it (not a silent
empty), and the lookup is a plain ENV read - never eval/ERB - so a config value
cannot run code. Design: `doc/config_secrets_design.md`.

## Usage

```bash
bin/harness                            # interactive, uses default model
bin/harness "fix the off-by-one in lib/foo.rb"
bin/harness -m other                   # pick another configured profile
bin/harness -d /path/to/project        # set the working directory
bin/harness --list-sessions            # list saved sessions and exit
bin/harness -r <id>                    # resume a saved session
bin/harness --continue                 # resume the newest saved session in this workdir
bin/harness --delete-session <id>      # delete one saved session (whole dir) and exit
bin/harness --no-auto-save             # disable periodic auto-save at prompt boundaries
bin/harness --system-file my.md        # override the system prompt
bin/harness -v                         # verbose: full prompt + raw response in the log
bin/harness -p basic16                 # output palette: default | basic16 | none
bin/harness --no-color                 # same as -p none
```

`/palette` shows or switches the output palette during a run; the choice is
saved with the session, so a resumed session keeps it.

Rendered output is typed (issue #303 / #146): the step boundary, the reasoning
line, the tool plan and every tool status verdict (`✓` / `✗` / `⚠` / `!` / `=`)
get their own color, and a multi-line command block gets a `  |` gutter.
Consent and grant dialogs are typed the same way (issue #388): a note line
states its KIND (`context` / `warn` / `alert` / `safe`) and the palette decides
the hue - a `MODEL VERDICT ... safe:` line green, a `dangerous:` one red, a
`DENYLISTED:` one red, an `UNSAFE:` one brown, a plain note the terminal's own
color - the option NUMBERS you pick from get cyan (gray was measured invisible
in a list), and the `[dialog]` marker stays recessive chrome
(`doc/dialog_colors_design.md`).
The two block boundaries - the start of an iteration and the start of the final
answer - are framed by the same 80-column gray rule that names the role
(`------- step 8 -------`, `------- model -------`), and the answer itself is
printed untouched.

`bin/rspec` runs the harness's own test suite (rspec), from any directory, in
one script with two modes (issue #396): bare `bin/rspec` runs the whole suite
across processes - half the cores, so a run leaves the box room (#738) - while
`bin/rspec <file> <opts>` is plain serial rspec exactly as typed, the debugging
path, because the gem groups BY FILE (one file is faster in one process) and
cannot pass `-e` / `--only-failures` through. `PARALLEL=false bin/rspec` runs
the whole suite serially. Numbers and why the two paths differ by machine:
`doc/dev_environment.md`.

Type a plain message to send it to the model. Lines starting with `/` are
commands. `/help` lists every command and topic; `/help <command>` shows one
command's accepted forms and `/help <topic>` one topic (keys, consent postures,
multiline input, sessions, ...) - the help text is generated from the command
registry (`doc/command_help_design.md`).
Multiline input: paste a block; the submit key sends it (Enter adds a newline).
Keys: `Ctrl+C` cancel/interrupt, `Ctrl+D` quit (empty prompt),
`Ctrl+G` write the buffer you are typing out to the external editor and take it
back as the draft (issue #298; `editor:` in the config, `--editor`, or
`$HARNESS_EDITOR`/`$EDITOR` - `doc/external_editor.md`),
Up/Down browse history. A line starting with `!` runs a shell command
locally instead of prompting the model (issue #129). `/yolo` [on|off|status]
toggles the YOLO posture: every `run.command` call then runs with no dialog
and no model check (issue #221). The one exception is a denylisted command: it
still asks, and its dialog does carry the model verdict when `command_safety_check`
is on (issue #382) - the check runs there so the verdict can be judged against a
command the denylist already refuses. The same posture covers FILE access
(read, write and delete) for paths inside the working directory - never a
sensitive path, never `local/`, never a path outside the workdir - and the
coverage is shown by `/grant` as a posture line (issue #274).
`/stream` [on|off|status] toggles streamed LLM responses (issue #28): each part
of an answer is then consumed as it arrives and the spinner line shows the newest
text of it with the rate it is arriving at, and `[STREAM]` is tagged wherever the
postures are shown - the spinner badge AND the idle prompt line (issue #387).
Before the answer starts (and in buffered mode) the spinner shows the rate of
the request that last completed (issue #285). The response the model loop
receives is identical either way; a streamed request is retried only until the
first part arrives.
The newest text is a fixed 60-character window: when older text was dropped it
starts with a single `…`, which REPLACES whatever the cut left at that point
instead of sitting in front of it (issue #364).
Initial posture: config key `streaming` (or a model profile's own key).

## Tool-result images

A tool may return an IMAGE: an MCP server (a Blender screenshot, a rendered
view), `file.image` (an image read off disk), or `web.fetch` (an image fetched
over http). Every such image is written as native bytes to the harness' blob
store (`.harness/content/<session-id>/`) and the model is given the PATH - the
form a text model can act on through the shell (`.harness/` is harness state,
so the shell reaches it, not the file tools). A disk image is pointed at by its
own path instead of copying the bytes the model can already open. A model whose
profile declares `vision: true` is ADDITIONALLY sent the pixels inline, but only
within the `mcp_images:` budget (the key governs every tool-result image, not
MCP alone): base64 costs 4/3 the file size, and one large render measured
~410K tokens - more than six times a 65 536-token context window. A profile
without `vision:` (and a run that resolves to no profile) is text-only: the harness
never guesses a model can see images. `/model` names which posture
the active model has. Design: `doc/mcp_images_design.md` (issue #449, extended
by #451).

## Regenerating the shell parser

The shell command allowlist is built on a Racc grammar:
`lib/shell_parser.y` is the source, and `lib/shell_parser.rb` is generated
from it (do not edit the `.rb` directly). After changing the grammar,
regenerate with:

```bash
racc -o lib/shell_parser.rb lib/shell_parser.y
```

(racc is already in the Gemfile, so `bundle install` provides it.)

## Commands

| Command | Description |
|---|---|
| `/grant` | Show all current grants (file/dir access + both command allowlists + web.fetch hosts) |
| `/clear [access\|commands\|shell\|hosts\|all]` | Revoke grants: bare = file/dir access; commands / shell / hosts clear the command and host allowlists; all clears every list |
| `/retry` | Re-send every job's pending chain after a failed request; tool work already done is kept, so each turn resumes from there |
| `/session` | Show a summary of the current session (id, counts, prompts, pending prompt, last stats, process id + kill hint) |
| `/session-clear` | Drop all conversation messages |
| `/compact` | Summarize the conversation to free context |
| `/save` | Save the session (conversation + access list) now |
| `/sessions` | List saved sessions |
| `/dialog [next\|prev]` | Re-print the open dialog's header while it waits for your answer, or walk to the next / previous one held behind it (`n` / `p` are shortcuts) |
| `/tag [label\|default]` | Show, set or clear this session's short unique label (usable with `--resume <tag>`) |
| `/tools` | List available tools |
| `/mcp` | List the MCP servers this run declared: whether each connected, the tools each contributed, and any startup problem |
| `/models` | Show configured models (default and active marked) |
| `/model [id]` | Show or switch the active model (by profile id) |
| `/param [key [value]]` | Show, override or reset a model parameter |
| `/ctx` | Show context usage (tokens, %, headroom, auto-compact status) |
| `/jobs [id]` | List every job on the registry's flat list with the foreground one marked; `/jobs <id>` (or `/jobs switch <id>`) makes another retained job foreground; `/jobs add` adds a sub-agent job with its own agent and makes it foreground; `/jobs delete <id>` removes a job from the run and its saved dir (the foreground job cannot be deleted) |
| `/replay [n] [job <id>\|all]` | Print the last recorded lines of the run (the tail a resume redraws) - n lines, one job's own tail, or every retained job's |
| `/reasoning [on\|off\|<lines>\|status]` | Show the reasoning text of the last response, or set how many lines of reasoning the console shows (saved with the session) |
| `/skills [name]` | List the project's skills (`.harness/skills/`), or print one skill's body |
| `/memory [name|N]` | List the project's memories (`.harness/memories/`), or print one note's body by name or number |
| `/plans [name\|N]` | List the project's plans (`.harness/plans/`) numbered, or print one plan's body by name or number |
| `/plan [on\|off\|status]` | Toggle planning mode: draft and iterate a stored plan before editing code |
| `/yolo [on|off|status]` | Toggle the YOLO consent posture: shell commands and file access in the workdir (saved with the session) |
| `/palette [name\|status]` | Show or switch the output palette (saved with the session) |
| `/stream [on|off|status]` | Toggle streamed LLM responses - show each part as it arrives (saved with the session) |
| `/markdown [on\|off\|status]` | Toggle markdown rendering of the assistant's answer - headings, bold/italic, code and tables get ANSI styling (saved with the session) |
| `/help` | Show command help |
| `/about` | Show the run's facts the startup banner no longer prints: model and endpoint, image posture, consent postures, palette, streaming, MCP servers and the input tips |
| `/exit` | Quit (auto-saves the session) |

## Tools

The model has access to these tools:

**Files** - `file.read`, `file.write`, `file.patch` (unified diff),
`file.search` (regex grep), `file.list` (glob), `file.info` (metadata),
`file.copy`, `file.rename`, `file.delete` (needs a DELETE grant),
`file.image` (returns a disk image to the model as pixels, or as a reachable
path for a text model; type sniffed from the bytes, same read grants as
`file.read`)

**Directories** - `dir.create`, `dir.delete` (a whole tree, validated up
front and logged path by path; needs one DELETE grant - so `rm -rf` through
`run.command` is never needed)

`git.grep` (search commit diffs for when code was added/removed),
`git.patch` (apply a diff that came **from git** - `git.diff`, `git.show`, a
`.patch`/`.bundle` - across multiple files in one call; `dry_run` validates it
without applying, `three_way` retries a failed apply as a 3-way merge). For
**editing** a file use `file.patch`: it locates hunks by matching context, so it
tolerates an imprecise diff, while `git.patch` requires the context to be exact.

**Shell** - `run.command` (full command shown, explicit Allow required
unless the prefix is already allowlisted or the posture you picked accepts it
(AUTO-APPROVE on a "safe:" verdict, or YOLO for everything); timeout-guarded,
output truncated)

**Session** - `harness.restart` (off unless config `restart_tool: true`): the
model ends the run and the `bin/harness` launcher re-enters the saved session
(`--resume` the exact id, handed over per invocation - with several harnesses
on one repo "the newest session" is a race, not a fact) on the code currently
on disk - the gesture for a session that develops the harness itself and has
just merged its own changes. The model leaves a note for its restarted self,
which the new run posts to the model as its first prompt. The session saves on
the way out; the launcher loops on exactly that one exit status, so crashes
and errors still exit through unchanged.

**Ruby scripts** - the harness seeds a per-project sandbox Gemfile at
`.harness/sandbox/Gemfile` so a model-run Ruby script gets pinned gem versions
instead of whatever happens to be installed on the box: run it through
`BUNDLE_GEMFILE=.harness/sandbox/Gemfile bundle exec ruby <script>`. The model
extends that Gemfile (it is gitignored, per-machine); `bundle install` runs as an
ordinary `run.command`. `doc/sandbox_gemfile_design.md`, issue #340.
**Web** - `web.fetch` (fetches one http(s) URL and returns the body as text;
the full URL is shown before anything is sent, and every host you have not
granted asks in EVERY posture - the shell postures are about shell commands, so
YOLO does not cover a URL. A saved grant covers that EXACT host only (never a
subdomain or a look-alike). Guards the model cannot configure: loopback,
private, link-local and multicast addresses are refused, redirects are
re-checked hop by hop, and a body larger than the fetch cap stops the download.
An image body (by Content-Type or magic bytes) is handed to the image path like
any other tool-result image, not dumped as text.
Design: `doc/web_fetch_design.md`)

**Meta** - `tools.list`, `tools.search`, `time.now`, `ui.notify` (progress
messages to your console), `ui.dialog` (ask the user a question and wait
for the picked option), `session.note` (one-line note in the model's own
context), `test.echo` (test-only)

**Skills** - `skills.list` (the project's skills: name + one-line description),
`skills.read(name)` (load one skill's body as instructions). Skills live in
`.harness/skills/` and are NOT part of the system prompt.

## Access model

- Grants are tracked per mode: **read**, **write** and **delete** are each
  separate. A write grant implies read on the same path; a read grant
  never implies write, and neither read nor write implies delete.
- Directory grants come in two tiers: *dir only* (direct children) and
  *recursive* (whole tree).
- The run starts with a **standing grant on the working directory** (issue #384,
  config `grant_workdir:`, default on): one recursive read+write+delete grant
  covering every path inside the project, so the model stops asking per file.
  It is a real stored grant - shown by `/grant` as "the working directory
  (recursive)", saved with the session, and removable mid-run with `/clear`. It
  is seeded before a session restore, so a resumed run ends with exactly the
  grants its session file saved (a `/clear` before saving is not undone by the
  resume). What still asks anyway: a path OUTSIDE the working directory, and a
  sensitive NAME (`.git`, `.harness`, `.env*`) - the guard is a name rule, so a
  grant on an ancestor never reaches it. Unlike the YOLO posture's coverage
  (#274), this config-declared grant DOES cover the owner's space `local/` - it
  is a decision you already made in your own config. `grant_workdir: false`
  restores the interactive per-path consent.
- When the model touches a path the standing grant does not cover, you are
  prompted with numbered choices including the intended purpose - no stored
  grant is ever made without you.
- File and directory deletes need their own DELETE grant.
- The YOLO posture covers file access too (issue #274): with it on, read, write
  and delete INSIDE the working directory run without a dialog. That coverage is
  a posture, never a stored grant (a resumed session cannot inherit it), it is
  shown by `/grant` as a posture line, and it never reaches a sensitive path,
  `local/` or a path outside the workdir. Every covered access is status-lined
  and written to harness.log.
- Shell commands ask unless the prefix is allowlisted or the consent posture
  you picked accepts it: AUTO-APPROVE on a "safe:" model verdict (issue #224)
  or YOLO for everything (issue #221). Postures are always the user's choice -
  the model never flips them. A model verdict is bound to its command by the
  NUMBER the model wrote, never by line position, and an answer that cannot be
  placed yields no verdict at all (plain dialog) - `doc/safety_check_design.md`.
  A command invoked BY PATH is grantable too (issue #417): `bin/rspec` offers
  the program itself and its DIRECTORY glob `bin/*`, which covers every program
  directly in that directory - including one the model writes there later, which
  is why the glob option states that boundary in the dialog and why the denylist
  matches a recursive-force delete by BASENAME (`bin/rm -rf /` is `rm -rf /`).
  A relative current-directory or traversing path (`./tool`, `bin/../evil`) is
  never globbable.
- A grant is a LEADING-WORDS rule (issue #96): it matches the command's opening
  words token for token, and everything after them is free - `git branch`
  stands for `git branch -D main`, and a verb grant (`rm`) stands for
  `rm -f tmp/x.txt`. A grant that already names a flag or an argument
  (`git log --oneline`, `cd C:/work/x`) pins exactly those words instead. Each
  "Always allow" option states which scope it is saving, so the scope is read
  at the moment the grant is made (`doc/command_grant_scope_design.md`).
- A web fetch asks on a SEPARATE axis: an ungranted host reaches the dialog in
  every posture (a YOLO decision about `git status` says nothing about a URL),
  the grant is for one EXACT host, and it only decides whether that host may be
  ASKED for - it never widens what the fetch may do to the address it resolves
  to. `web_fetch_allow_private: true` is the only way to reach a local or
  internal endpoint, and it is a config key, so the model cannot set it
  (`doc/web_fetch_design.md`).
- Every consent LIST is revocable from the CLI (issue #104): `/clear` (or
  `clear access`) for file/dir grants, `clear commands` for the `run.command`
  prefixes, `clear shell` for the `!` prefixes, `clear hosts` for web.fetch
  hosts, `clear all` for all of them at once. A revoked entry applies to the
  NEXT command or fetch of a run already in progress - no restart - and `/grant`
  names the form that revokes each list it shows.
- Every NON-default posture is labeled so you can see what a run will do
  before you type anything: the startup banner ("Command consent: MANUAL -
  ..."), the prompt line ("[model (effort)] [MANUAL] [STREAM] [job 0 main] >")
  and the spinner line. The prompt and the spinner build those tags from ONE
  builder (`MainLoop.mode_badge`), so a posture cannot read differently in the two
  places (issue #387). The JOB you are talking to is tagged too, on both lines,
  from one builder (`MainLoop.job_tag`) - `[job <id> <kind>]`, the main turn
  included, so a run with several jobs never leaves you guessing which one a
  wait line belongs to (issue #548). The spinner line also carries the turn's
  elapsed time after
  the glyph and the posture badge at its end
  ("⠼ 12s Sending (model / api type)...
  🧠 12% (160K) [YOLO]") - and while a request is in flight, a tokens/second
  rate: the live rate of the answer streaming in, or the rate of the request
  that last completed during the wait before it ("... 🧠 12% (160K) 31 tok/s
  (last) [YOLO]", issue #285). A '~' marks a rate the harness estimated rather
  than one the server measured. On the spinner the number keeps its own column
  (one decimal always, a leading space reserving the tens column: " 9.0",
  "99.9") so it does not shift the badge after it as the rate changes, and every
  frame erases the line before drawing it (issue #364).
- While a TOOL runs the same line names the tool instead of the model request
  that produced it ("⠼ 41s run.command: bundle exec rspec spec... 🧠 22% (160K)
  [YOLO]", issue #362): a tool round has no request in flight, so it shows no
  rate, and a long run no longer reads as "Sending (model)...". Only the tool
  name and the command's short handle are shown - never its arguments.
- While a streamed model is WRITING a tool call, the line names that phase too
  ("⠼ 18s Sending (model / api type)... writing tool call: file.write 🧠 22% (160K)
  [STREAM]", issue #368). Before this the answer's newest text just sat there with a
  falling tok/s number for the whole tool call, because a tool call's arguments arrive
  as fragments and no text arrives during them - a frozen tail plus a decaying rate,
  which reads as a dead connection. Buffered mode cannot show this (there is no
  partial state to label) and keeps the plain request line.
- The disaster denylist overrides every posture AND every stored grant: a
  well-known disaster (`rm -rf`, `mkfs`, `dd of=/dev/`, `sudo`, `git push -f`,
  `curl | sh`, a fork bomb, `format C:`, `diskpart`, `del /s /q`,
  `Remove-Item -Recurse -Force`, ...) always reaches the dialog as a one-off
  Allow, with no "Always allow" option offered (issue #221). Its detection is
  raw-text, so a disaster word sitting inert inside a quoted string is flagged
  too; `command_safety_auto_approve: denylist` is the only way to let a real
  "safe:" verdict auto-approve such a match (config-only, `run.command` path
  only, every override logged with the verdict that allowed it - issue #389,
  `doc/denylist_safe_approve_design.md`). With that key off the floor is
  absolute.
- Sensitive files/dirs (`.env*`, `.git/`, `.harness/`) can never be granted -
  the guard protects the working tree's own git and harness state. A nested one
  inside a scratch zone (`tmp/scratch/<n>/`, `tmp/keep/<n>/`) is exempt, because
  there it is a disposable clone the harness created and the zone is meant to be
  deletable (`doc/sensitive_paths_design.md`).
  `.harness/skills/` is the other exemption: a skill is repo content the owner chose
  to keep, so its files are grantable for read, write and delete like any other
  file. A `.env*` name stays blocked there too, and the rest of `.harness/` stays
  ungrantable.

## Where things live

All harness state lives in `.harness/` inside the working directory:

```
.harness/
  harness_history   # prompt history
  allowed_commands.yml  # run.command prefix allowlist (separate from...)
  shell_commands.yml    # ...the `!` local shell allowlist (issue #129)
  allowed_hosts.yml     # web.fetch host grants (exact hosts only, issue #33)
  sessions/         # saved sessions (one directory per session, issue #113)
    <id>/           # all of a session's state lives in here (issue #207)
      session.json  # the saved session (conversation + access list)
      harness.log   # that session's request/tool log
      harness_history  # that session's prompt history (issue #119)
  content/          # tool-result image blobs, native bytes (issue #449):
    <id>/           # one dir per session id, so a saved session's named path
                    # still resolves when that session is resumed
  skills/           # the project's own skills (issue #12) - the ONE part of
    <name>/SKILL.md # .harness/ that is git-tracked and grantable
  sandbox/          # the model-managed Ruby sandbox (issue #340): a seeded
    Gemfile         # Gemfile the harness writes but the model extends; gitignored
                    # like the rest of .harness/ (per-machine, not repo content)
```

`.harness/config.yml` is no longer auto-created there (issue #260): the
template goes to the user home, and a file in the project's `.harness/` is a
deliberate per-project override.

`.gitignore` keeps `.harness/` ignored EXCEPT that skills subtree
(`.harness/*` + `!.harness/skills/`) - a negation under `.harness/**` cannot
re-include anything, because git skips the excluded directory.

## Project layout

```
lib/skills.rb       # the skills loader (.harness/skills) - index + body on demand
harness.rb          # entry point
lib/sandbox_gemfile.rb  # the harness-seeded, model-managed Ruby sandbox (.harness/sandbox)
bin/harness         # launcher (env, rbenv, bundle)
bin/rspec           # test runner: whole suite in parallel, serial with args or
                    # PARALLEL=false (issue #396; doc/dev_environment.md)
CHANGELOG.md        # GENERATED per-issue history, regenerated on request
                    # (doc/changelog_generation.md; harness.md holds coding rules only)
lib/cli.rb          # option parsing, REPL loop, input handling
lib/harness.rb      # tool loop, tool execution, registry
lib/llm_client.rb   # HTTP, retries, request building
lib/session*.rb     # conversation state, save/resume/compact
lib/file_list.rb    # access grants (read / write / delete, files and dirs)
lib/sensitive_files.rb  # the sensitive-name patterns + the scratch-zone shape
lib/git_runner.rb   # safe git invocation base for the git tools
lib/shell_tokenizer.rb  # StringScanner lexer for shell commands
lib/shell_parser.y  # Racc grammar source (regenerate .rb with racc)
lib/command_handler.rb + lib/commands/*.rb  # one class per /command
lib/command_help.rb + lib/help_topics.rb + lib/ui/help_renderer.rb
                    # /help data (per-command entries, topics) and its renderer
lib/ui/width.rb     # the width rule: a column count or a terminal percentage,
                    # resolved against the sink the text is written to
lib/tools/*.rb      # one file per tool
tmp/scratch/<n>/    # transient model scratch (probes, -a copies, dumps); deleted
                    # when its PR merges
analysis/<n>/       # the COMMITTED evidence of issue #<n>: a repro script that runs
                    # from a fresh clone (repro.rb) and/or a measurement script
                    # (measure.sh). Tracked, like doc/.
tmp/keep/<n>/       # measurements an OPEN issue #<n> still quotes that CANNOT be
                    # committed (a real repo clone, a large dump); gitignored, local
                    # to one machine, deleted when that issue closes
local/              # the owner's own working files (sample data, notes): the
                    # model may read them, never writes or deletes there
config/system_prompt.txt                  # built-in system prompt
doc/*.md            # design documents (why a subsystem is shaped as it is)
doc/dev_environment.md  # which Ruby/git runs where (CI vs local), pinned
doc/changelog_generation.md # how CHANGELOG.md is generated, and its lag rule
doc/rubocop_style.md    # which style rules the cops enforce, and why the rest
                        # are off (measured against rubocop 1.92)
doc/sensitive_paths_design.md  # the sensitive-path guard and its scratch-zone
                        # exemption
doc/external_editor.md   # Ctrl+G -> external editor: why a key, how the
                        # buffer snapshot and the child spawn stay off each
                        # other's terminal
doc/llm_stats.md        # the server-reported performance fields a response
                        # may carry (cache depth, phase durations, draft
                        # counts), the wire names they come from, and why
                        # they are never summed across a turn
doc/truncation_design.md # what a finish reason is for, what each endpoint
                        # reports, what the harness does with it, and the
                        # silent argument-parse swallows it replaced
doc/compaction_cache_design.md # why every advisory fork (both compacts + the
                        # safety check) sends the full chain AND the live turn's
                        # tools: a prefix cache matches the RENDERED prompt
doc/config_secrets_design.md # config ${NAME}: a secret read from ENV, never in
                        # the file; plain ENV read (no eval/ERB), unset = startup error
```
