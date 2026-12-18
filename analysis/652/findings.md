# Issue #652 - where a resume actually spends its time

Measured 2026-12-17 on the machine the report came from (Windows 11 + MSYS2,
native Ruby 4.0.10, `host_os=mingw32`), from a fresh checkout with:

```
ruby analysis/652/measure_read.rb <dir> <uuid>   # the read half alone
bash    analysis/652/measure.sh                  # end to end, RUNS=3 per variant
```

The fixture (`make_fixture.rb`) is SYNTHETIC: it writes the layered save layout
(`doc/session_layers_design.md`) into `tmp/scratch/652/**` - no real session is
read or copied. Each timed run is a real `bin/harness --resume <uuid>` in that
scratch project dir with `/exit` piped as its only input, so it boots, restores,
reaches the first prompt boundary and saves on exit - and never contacts an LLM.
Wall time on this host is noisy (a bare process spawn is ~0.9 s and cold-cache
runs vary by 2x), so each variant is timed 3x and reported min / median / max.

## The read half is not the problem

A saved run with **8 jobs x 2000 messages = 3.6 MB of chain on disk**:

```
resolve id           5.4 ms
read system          4.1 ms   (970 bytes, 8 jobs indexed)
job_restores        38.6 ms   (8 jobs, 16000 chain messages)
list sessions        5.9 ms   (5 sessions found)
```

Under 40 ms to find the record and parse every job's chain, including the
#650 `messages.json` split. Ten times that data is still well under a second.

## End to end (seconds, min / median / max of 3)

```
ruby -e nil                                     0.92
bundle exec ruby                                2.96
require 'harness'                               5.74
bin/harness --help                              7.11

resume=no  jobs=1  msgs=100   mcp=0  runs=1     8.99 /  9.22 /  9.49
resume=yes jobs=1  msgs=100   mcp=0  runs=1     9.09 /  9.17 /  9.43
resume=yes jobs=1  msgs=2000  mcp=0  runs=1     9.23 /  9.38 /  9.68
resume=yes jobs=4  msgs=2000  mcp=0  runs=1     9.18 /  9.77 /  9.91
resume=yes jobs=8  msgs=2000  mcp=0  runs=1     9.44 /  9.55 /  9.69
resume=yes jobs=8  msgs=2000  mcp=2  runs=1    14.33 / 14.61 / 14.79   mcp-connected=2
resume=yes jobs=8  msgs=2000  mcp=0  runs=30    9.52 / 10.15 / 10.24
```

## What the numbers say

1. **Restoring costs ~0.4 s.** A 1-job resume and an 8-job / 3.6 MB resume are the
   same within noise (9.17 vs 9.55). 30 other saved runs in the working directory
   add ~0.6 s. The per-job multiplication that used to dominate is gone - #662
   (`79aca46`, MCP connect gated by the manifest) and #650 (`b0a747a`, chain in its
   own messages.json) are why. **The original #652 report is explained by what is
   left, which is not session data.**
2. **~7 s of the ~9 s is process boot**, before any harness work: Ruby spawn 0.9 s,
   bundler +2.0 s, the harness' own `require` graph +2.8 s, launcher/option parse
   to ~7 s. `require 'harness'` pulls, eagerly and at file load: `kramdown/ansi`
   846 ms, `tins` 479 ms, `nokogiri` 378 ms, `reline` 310 ms (measured in one
   process, so they are additive). `kramdown/ansi` is the clearest candidate:
   `lib/ui/spinner.rb:4` requires it at load, and the spinner is always built while
   the markdown posture (`markdown:`, default OFF) is what actually needs it.
3. **MCP is the one big per-run cost after boot: ~2.5 s per configured server,
   connected serially** (mcp=2 adds ~5.1 s on top of the same 8-job resume).
   It is paid ONCE per run, not per job - `mcp-connected=2` with 8 jobs - which is
   exactly what #662 bought.

## Consequences for the open issues

- **#687** (build `Mcp::Manager` + `ToolRegistry` once in the run owner and share
  them into every job Harness) no longer buys startup time: with the manifest
  gate, a run of 8 sub-agents already connects each server once. Its remaining
  value is structural (one manager to share/close) and it only pays when a run
  holds several FULL-manifest jobs (`/jobs add` of kind `command` / `timed`).
- The cheap wins this measurement points at are (a) lazy-`require` of
  `kramdown/ansi` out of `lib/ui/spinner.rb` (~0.85 s off every start), and
  (b) connecting MCP servers concurrently, or off the startup path (~2.5 s per
  server beyond the first).
