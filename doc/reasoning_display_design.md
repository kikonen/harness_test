# Reasoning display design

How much of the model's reasoning (the `plan:` entries) the run DRAWS:
off, in full, or capped at n wrapped lines per entry. Issue #784. The bare
`/reasoning` dump of the last response (issue #98) is a separate operation.

---

## The posture

`SystemSettings#reasoning_lines` is a COUNT, not a switch:

- `nil` - no cap (the default, what `/reasoning on` sets): every entry in full.
- `0`  - nothing drawn (what `/reasoning off` sets): the entries stay recorded.
- an Integer - the ceiling on the WRAPPED console lines ONE entry may take.

It is a run-wide viewing posture, set by `/reasoning [on|off|<lines>|status]`,
seeded at startup from the `reasoning_lines:` config key, and saved with the
session (`system.json`) so a resume keeps it.

## The cap lives in the renderer

`UI::Renderer` takes `reasoning_lines:` and applies it where a `:plan` entry
is drawn - `cap_reasoning` in BOTH render paths (markdown on and off): at most
n lines, head and tail when something is cut (the same half split
`OutputBudget#fit` makes over lines) and ONE marker line inside the ceiling
naming what was cut and how to see all of it (`REASONING_MARKER`). A cap of 0
renders the entry as the empty string.

The cap is a VIEWING decision, so it sits at the draw, never at the store:
the record keeps every entry whole. That is also what makes one posture cover
every surface - the console (`MainLoop#render_event`), `/replay` and the
resume redraw (`StartupBanner`) all draw through `UI::Renderer#line`, so all
three obey the same cap with no per-surface code. The three surfaces skip an
entry whose rendered line is empty, so a cap of 0 leaves no blank gap.

The spinner's 60-char thinking tail (`StreamPreview`) is deliberately NOT
capped: it is a live glance, not a drawn entry. `step_display` stays the
blunt whole-step-block switch; this setting only tunes the reasoning text.
