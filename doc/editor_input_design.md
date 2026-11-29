# UI::Editor input design

Design doc for `lib/ui/editor.rb` (the Editor core) and the prepended Reline
patch modules in `lib/ui/reline_patch/` (`esc_state.rb`, `esc_cancel.rb`,
`paste_guard.rb`, `enter_policy.rb`, `lf_submit.rb`, `ctrl_a.rb`, `ctrl_g.rb`,
`windows_esc_hook.rb`). The source files keep a 3-line pointer here; the
rationale lives here.

Verified against reline 0.7.0 / Ruby 4.0 as of 2026-11-03.

## One primitive, three users

`UI::Editor` is the shared keyboard reader (issue #36 / #198). Its callers
share one code path so no two can race for the keyboard:

- **Mid-turn steering** - the drain loop peeks `stdin.input_pending?` on
  every tick (cross-platform, no reader thread - see `doc/worker_design.md`); on a
  hit it opens the editor ON THE MAIN THREAD with prompt `> `
  (`MainLoop::NOTE_PROMPT`). Because the main thread owns the keyboard for the
  whole read, the #198 stuck-dialog / lost-line bug class dies by construction.
  Steering reads through the run's SHARED path, so that label is per-read
  (issue #561): `MainLoop#read_pending_note?` reuses the loop's own `input_path` -
  the same object the idle prompt reads through - because `MainLoop#commit_read`
  needs its `command_handler` (dropping it would kill mid-turn `/commands`).
  The idle label, `MainLoop::IDLE_PROMPT = "  "`, is a continuation marker that reads
  correctly only under a modeline ending ` > `; a mid-turn read has no modeline
  above it, so inheriting it there is invisible and an accidentally-opened
  editor looked like a frozen turn. `InputPath#read(prompt:)` labels ONE read
  and restores the path's own label, so neither read leaks into the other.
- **Dialog choice line** (issue #198 phase 2) - on a tty the dialog routes its
  single-line choice read through the editor too.
- **CLI idle prompt** (issue #198 phase 3) - multiline `#read_multiline`: Enter
  inserts a newline (typed or pasted); the submit key submits the whole buffer;
  an Esc'd draft is NOT discarded, it is prefilled on the next prompt.

**The idle prompt is the same peek-gated read as steering** (issue #286, "one input
path"): `MainLoop#idle_read_eof?` is the idle half of that path and `read_prompt` is
gone. The peek gates it only where the peek is trustworthy (`#idle_read_peek_gated?` -
a stdin that answers `input_pending?`, or one the loop holds raw); on a cooked console
where the raw hold is refused the idle read stays modal, because there the peek cannot
report a keypress until a whole line has arrived. See `doc/unified_loop_design.md`.

## Two read paths, chosen at read time

- **tty** - Reline reads (`#read` single-line, `#read_multiline` multiline). Esc
  keeps the buffer as a draft (`cancelled?` + `whole_buffer`), ^C aborts with a
  clean Interrupt, Ctrl-D on an empty line is `:eof`. A previously cancelled
  draft returns prefilled via Reline's `pre_input_hook`.
- **non-tty** (pipes in specs, dumb terminals) - plain `gets()`, one line per
  read (a pipe has no Ctrl+Enter): a line is `:submitted`, a blank line is
  `:empty`, stream close is `:eof`. Backslashes are content, never continuation
  markers (issue #91).

The routing guard is `is_real_tty_stdin?`: take the Reline path ONLY when
`$stdin` IS a terminal AND the passed io is that same stream (same object or
same fileno). A fake `tty?` stream with its own fileno falls to the dumb path,
so a spec can never block on the real console (the bug class behind issue #202's
"stuck" look).

## EditorResult status contract

`EditorResult(text, status)`. `status` is one of `:submitted / :empty /
:cancelled / :eof` (plus `:edited` after a Ctrl+G hand-off). Each caller
interprets a status in its own domain:

| status | steering flow | dialog | CLI idle prompt |
|--------|---------------|--------|-----------------|
| `:submitted` | send as note | record choice | send to model |
| `:empty` | "no note" | re-prompt | (idle: ignored) |
| `:cancelled` | - | cancel dialog | keep draft, prefill next prompt |
| `:eof` | abort turn | cancel dialog | quit |
| `:edited` | buffer edited out-of-band | - | - |

## Prepended Reline patch modules

These files patch a third-party class (`Reline::LineEditor`, and on Windows
`Reline::Windows`), so they live in their own namespace `UI::RelinePatch`
(`lib/ui/reline_patch/`), NOT inside `UI::Editor`: `editor.rb` is the only
file that writes `class Editor`, and each patch file opens
`module UI; module RelinePatch` and defines exactly one module. The name says
what they are (patches onto Reline) and, unlike a bare `UI::Reline`, it cannot
shadow the reline gem's top-level `Reline` for the 20+ unqualified `Reline.`
calls `UI::Editor` makes.

`Editor.install_reline_patches!` mutates GLOBAL Reline state once per process:
it prepends each patch module onto `Reline::LineEditor` (idempotently - only if
not already present) and binds the submit keys. Install order is `Editor::PATCH_ORDER`
and is load-bearing (last prepended = highest priority on a keypress); the
install-idempotency and key-binding specs pin it.

- `EscState` - the marker byte shared between the Esc patch and the Windows hook.
- `EscCancel` - a bare Esc marks the read cancelled and leaves the buffer
  INTACT (the caller hands it back as a prefilled draft).
- `PasteGuard` - shared by the Enter and LF patches: a pasted blank line never
  submits mid-paste (nor just after a paste, within the grace window).
- `EnterPolicy` - opt-in "double Enter submits" for setups where no submit key
  reaches the terminal; its process-global enabled flag is the module's own
  accessor (set via `Editor.submit_on_enter=`).
- `LFSubmit` - Ctrl+Enter arriving as LF (byte 10) on a remote host seen
  through Windows Terminal; guarded by the same `PasteGuard`.
- `CtrlGHandoff` - Ctrl+G hands the buffer to an external editor; the snapshot
  rides on the module's own accessor, and the READER (not the key patch) spawns
  the editor because Reline must have left raw mode first. Full design:
  `doc/external_editor.md`.
- `WindowsEscHook` - on the Windows IOGate a bare Esc is a virtual key, not a
  byte; translated to `EscState::ESC_MARKER` (auto-repeat guarded).

## Control-key detection

Reline hands a control key's char to `#input_key` as a **one-character String**
(`"\a"` for Ctrl+G), not an Integer; a pasted block
arrives as a longer String whose first byte must not be mistaken for the key.
`UI::Editor.control_key?(char, byte)` is the ONE rule every intercepted control
key shares - a new control key costs a byte constant plus one call, not another
hand-copied String-vs-Integer test (issue #236).
