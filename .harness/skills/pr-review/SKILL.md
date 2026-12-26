---
name: pr-review
description: Concurrent multi-lens PR review using parallel sub-agents optimized for shared prefix caching and interleaved I/O.
---

# PR Review (Concurrent Sub-Agent Protocol)

## 1. Prepare Shared Context (Parent Agent)
Run `git diff master...HEAD` (fallback: `git diff --cached`) once. Keep the diff verbatim so every sub-agent receives the **exact same byte-for-byte prefix** before its lens prompt.

## 2. Spawn Sub-Agents Concurrently (3 Parallel Workers)
Launch all 3 sub-agents in parallel in a single turn. Structure every sub-agent prompt identically:
`[Shared Rules] + [Verbatim Diff] + [Lens Instruction]`

- **Worker 1 — Bugs & Silent Failures:**
  Audit changed logic for edge cases, off-by-one errors, race conditions, empty catch blocks, and swallowed errors. Inspect surrounding files via read-only tools if call-site context is needed.
- **Worker 2 — Contracts & Types:**
  Verify function signatures, broken invariants, unsafe casts, and interface mismatches across callers.
- **Worker 3 — Tests & Docs:**
  Check whether modified behavior has matching test assertions and whether comments, docstrings, or docs became stale.

## 3. Worker Constraints (Read-Only & Compact Output)
- Use read-only tools only (`read`, `grep`, `glob`). Never modify files.
- Keep responses concise (`max ~400 tokens`): output lines formatted as:
  `file:line | [BLOCKING|IMPORTANT|NIT] | issue -> 1-sentence fix`
- If no issues exist for your lens, output `CLEAN`.

## 4. Merge & Optional Simplifier Pass
- Deduplicate findings by `file:line`, sort by severity (`BLOCKING` -> `IMPORTANT` -> `NIT`), and present a unified report.
- Do not blindly trust results from workers.
- Only spawn a 4th **Simplifier** sub-agent if the user asks for refactoring suggestions or the diff has high cyclomatic complexity.
