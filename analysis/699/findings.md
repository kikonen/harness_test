# Issue #699 - random input freeze: investigation findings

Verified 2026-12-16 against the reporting host (MSYS2 UCRT64 terminal, native
Windows Ruby). Investigation only - no fix attempted. Branch:
`research/699-input-freeze`.

## 1. Host shape (probed, not inferred)

- Native Windows Ruby: `C:/app/Ruby40-x64`, Ruby 4.0,
  `RbConfig::CONFIG["host_os"] == "mingw32"`.
- MSYS2 UCRT64 shell (`MSYSTEM=UCRT64`, `TERM=xterm-256color`); stdin for the
  harness is the MSYS pty's pseudo-console for Win32 child processes.
- Reline 0.7.0 (per Gemfile.lock) resolves **Reline::ANSI**, not
  Reline::Windows: the gate decision in `lib/reline/io.rb#decide_io_gate`
  detects `msys_tty?` and deliberately falls back to ANSI over an MSYS pty
  (upstream reline#903).
- `IO#input_pending?` does NOT exist in this Ruby build
  (`$stdin.respond_to?(:input_pending?)` -> false); `IO#wait_readable` is the
  built-in C method (`source_location` nil).

## 2. Harness read paths on this host (file:line as of 6eee50d)

- `MainLoop.hold_raw_stdin` (lib/main_loop.rb:394) is refused:
  `windows_console_host?` matches `mingw32`, so the harness never holds stdin
  raw; the `cooked!` in `run`'s ensure is a no-op here.
- `idle_read_peek_gated?`: `input_pending?` absent AND raw hold off -> the
  idle read is **modal** (one blocking Reline read). Background dialog
  requests queue until a line is submitted (issue #473 design, not #699).
- Idle prompt and steering note: `InputPath#read` -> `UI::Editor
  #read_multiline` (lib/ui/editor.rb:169) -> `Reline.readmultiline`.
  Dialog choice: plain `Console#gets` (lib/ui/console.rb:62) -> `IO#gets`.
- Only the MAIN thread touches stdio: Spinner has no background thread by
  design (lib/ui/spinner.rb header); worker/runner threads read pipes, never
  stdin. Concurrent stdio access cannot be the cause.

## 3. Reline 0.8.0 does not change this path (measured by diff)

- `lib/reline/io/ansi.rb` 0.7.0 -> 0.8.0: one line (conditional
  `require 'io/wait'`). `lib/reline/io.rb` gate decision: identical.
- The Windows work in 0.8.0 (PR #917, io-console `IO#console_input_events`)
  targets Reline::Windows - the gate this host never selects. Updating reline
  is reasonable hygiene but is NOT a fix for #699.

## 4. The same bug family is fixed upstream - only for the gate we do NOT use

- rubyinstaller2#288 (still OPEN): "Open3.capture2 makes the IRB console
  unresponsive", Windows 11, reproduced Ruby 3.1 through 3.4, intermittent,
  recovery by kill. Cross-filed as reline#827.
- reline#875 (merged 2025-12-28, included in 0.7.0) found the mechanism:
  `dup2()` in Ruby's child-process redirection **closes reline's console
  handles; reline kept using the closed handles -> input wedge**. Fixed by
  pre-duplicating the handles via `DuplicateHandle` (verified present in the
  local 0.7.0 `lib/reline/io/windows.rb`). Also covers reline#545/#676.
- That fix guards only Reline::Windows' raw Win32 handles. Reline::ANSI - our
  gate - reads through Ruby IO on fd 0 and has no equivalent guard, and there
  is no known upstream report of an ANSI-over-MSYS-pty wedge yet. #699 is
  plausibly the ANSI-gate sibling of #827: the harness runs external commands
  constantly (consent shell, git, gh, sub-agents) and the freeze is random.

## 5. Candidate mechanisms (ranked)

1. Redirection/fd interaction: child-process spawn clobbers the fd-0 state
   behind the reads (the dup2 family above). Predicts exactly what is
   reported: Reline reads AND plain `gets` freeze together.
2. ConPTY/pty wedge below Ruby (conhost / msys-pty relay). Distinguishable:
   terminal echo also stops, and no Ruby-level block site is found.
3. Reline-ANSI specifics on this fd: `cursor_pos_internal` sends a DSR cursor
   query (`ESC[6n`) inside a raw-mode toggle on render paths, and
   `read_bracketed_paste` waits for the `ESC[201~` marker with an INFINITY
   timeout. Both are bounded or paste-specific - a weaker fit for "random and
   unrecoverable" than 1 and 2.
4. `inner_getc`'s INFINITY poll (`wait_readable(0.01)` loop): if select
   misreports on this handle the loop spins. Check CPU during a freeze:
   ~100% CPU = spin, ~0% = blocked read.

## 6. Instrumentation on this branch

- `lib/freeze_watchdog.rb` (opt-in: `HARNESS_FREEZE_WATCHDOG=1`): while the
  run is interactive, `touch dump.trigger` in the harness working dir and
  `tmp/reline_freeze.log` gets every thread's backtrace plus gate/env/stdin
  state. Reading the log:
  - main thread inside `getbyte` / `gets`: blocked read at the fd - points at
    mechanism 1 or 2;
  - inside `wait_readable` / select: polling wedge - mechanism 4;
  - NO log at all after touching: whole-process wedge below Ruby -
    mechanism 2.
- `analysis/699/probe_input_state.rb`: run in the same terminal during normal
  operation to characterise the fd (tty?, gate, select behaviour, line reads).

## 7. Open questions for the owner (answer in issue #699)

1. Which terminal hosts the MSYS2 window: mintty, Windows Terminal, or
   ConHost (`echo $MSYSTEM` says the shell, not the window app)?
2. When frozen: does typed text still ECHO on screen? Does the harness's
   idle status line keep redrawing? Is CPU high or zero?
3. Does a freeze correlate with heavy external-command activity (shell tool
   calls, sub-agents, git)?
4. With the watchdog on: does `dump.trigger` produce `reline_freeze.log`, and
   what is the main-thread backtrace in `tmp/reline_freeze.log`?
