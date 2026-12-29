# Response performance stats (issue #251)

The harness already logged what IT could measure: request bytes, per-attempt
duration and the token counts (`RESP:` in context.log, the `📊` part of the
stats line). Issue #251 asks for what the SERVER measured instead - a server
knows how much of the prompt it re-used from its KV cache and how long each
phase took, and neither is inferable from the client's wall clock.

`LLM::UsageStats` (lib/llm/usage_stats.rb) is the single place that names
these fields. It normalizes them from either wire shape and formats them; the
backends only hand it the parsed JSON.

## The rule: normalize what the server actually sent

Every extended key is OPTIONAL and appears only when the response carried it.
Zero-valued fields are dropped (a cache miss is not a measurement), malformed
ones are dropped, and nothing is ever derived from a field the server did not
report. The three core keys (`prompt_tokens`, `completion_tokens`,
`total_tokens`) are unchanged: `TurnEngine#call_llm` sums them and compaction /
`/ctx` read them, so the arithmetic that decides a compaction is untouched.

## Wire names, and where each was read

Verified against upstream sources on 2026-10-24 (no live local server here -
the specs' fixtures are synthesized from these published shapes, which is why
they are quoted here rather than "measured").

### Native Ollama `POST /api/chat` (ollama/ollama, `api/types.go`, `Metrics`)

| wire field | on the wire | normalized to |
| --- | --- | --- |
| `prompt_eval_cached_count` | int | `cached_tokens` |
| `prompt_eval_duration` | integer **nanoseconds** | `prompt_eval_ms` |
| `eval_duration` | integer **nanoseconds** | `eval_ms` |

`docs/api.md` states the nanosecond unit and gives the rate recipe
(`eval_count / eval_duration * 10^9`), and its own example body carries
`"prompt_eval_duration": 130079000`. `api.Duration.MarshalJSON` marshals a Go
duration as a string ("1m2.5s"), and that form belongs to the `keep_alive`
REQUEST field - but because the type is the same, `duration_ms` accepts the
string form too rather than betting on one marshal path. `total_duration` and
`load_duration` are deliberately not read: they cover model loading and the
whole request, not the phase the harness would act on.

### llama.cpp `POST /v1/chat/completions` (ggml-org/llama.cpp, master)

`tools/server/server-task.cpp` `usage_json_oaicompat()` adds
`usage.prompt_tokens_details.cached_tokens`; the same file attaches a
`timings` object to the response (`stats.to_json()`, on the LAST chunk when
streaming). `tools/server/server-common.cpp` `server_slot_stats::to_json()`
is what `timings` holds:

| `timings` field | normalized to |
| --- | --- |
| `prompt_ms` | `prompt_eval_ms` |
| `predicted_ms` | `eval_ms` |
| `prompt_per_second` | `prompt_tokens_per_second` |
| `predicted_per_second` | `completion_tokens_per_second` |
| `draft_n`, `draft_n_accepted` | kept as-is (speculative decoding) |

`cache_n`, `prompt_n`, `predicted_n` and the per-token columns are NOT read:
each is another route to a number already normalized (cached count, token
counts, one token divided by a duration), and keeping the server's rate is a
single-source decision - a reported rate wins over a derived one.
`draft_n`/`draft_n_accepted` appear only when drafting is on, so they are
shown as a pair or not at all.

Ollama's `/v1` shim (`openai/openai.go`) produces the same
`prompt_tokens_details.cached_tokens` on the OpenAI shape, so one reader
covers both endpoints.

## The prompt rate uses the UNCACHED prompt tokens

`prompt_eval_duration` is the time over the tokens the server actually
processed, and `prompt_eval_cached_count` / `cache_n` say how many it skipped.
Dividing the whole `prompt_tokens` by that duration overstates the speed by
exactly the cache hit, so `uncached_prompt_tokens` does the subtraction both
servers do in their own CLIs (`ollama` prints `prompt eval rate` from
`(PromptEvalCount - cached) / PromptEvalDuration`; llama.cpp's `prompt_n` is
the processed count). A cache hit therefore shows up as "N cached", not as a
prompt that got mysteriously fast.

## Per-request numbers never get summed

Cache depth and durations describe ONE request. A turn is a loop of requests,
and summing their cache depths would report a total no measurement supports.
`performance_snapshot` therefore captures one response's performance with its
own token counts riding along (a rate is never displayed next to another
request's counts), and `TurnEngine#call_llm` keeps the LAST request's snapshot -
the last call describes the cache state the next request will face, which is
the same reason `last_prompt_tokens` is not summed (issue #81).

`stats[:performance]` (nil when the server reported nothing) travels into
`Session#record_stats` and is saved with the session, so /session after a
resume still reports the last measured turn.

## Where it surfaces

- context.log `RESP:` line: `... in 4.21s - 1000 -> 50 tokens | 768 cached |
  prompt 565.2 tok/s | gen 38.2 tok/s`. When the response reported neither
  counts nor performance the note is empty, exactly as before.
- stats line (`⏱ … | 🔄 … | 📊 … | ⚡ 768 cached | prompt 200 tok/s | gen 38.2
  tok/s | ctx`) - the `⚡` part is absent when nothing was measured.
- `/session` last-request line, same fragments.

## The stats line of an ABORTED turn (issue #567)

A turn killed mid-loop (a stream lost, a tool that raised) used to end on a bare
`[task error]` line: no elapsed time, no idea how many rounds completed. The
measurements are now published as harness state as the turn runs
(`TurnEngine#open_turn_stats` before each request leaves, closed by
`#close_turn_stats` when the answer commits), so `#aborted_turn_stats_line` can
answer for the job that ran the turn after it stopped.

Two rules keep the line honest:

- it names the iterations that ANSWERED out of the ones SENT
  (`🔄 2 of 3 iterations answered`) - the loop counter runs ahead of the requests
  that returned, so a request that dies mid-stream is a counted one that never
  came back, not an unstarted turn.
- it carries NO `📊` and no `⚡` segment. `total_usage` and the performance
  snapshot describe requests that returned; attributing them to the turn that
  aborted would report a token bill the aborted request never paid. `⏱` and `🧠`
  stay because they describe the turn itself.

A turn that answered NO request reports nothing: an elapsed time alone over a
turn that got no answer reads as a whole turn's duration. A turn that committed
already printed its own line and never gets a second one.

## What #285 (tok/s in the spinner) reads

Issue #285 asks for a live rate on the spinner. A spinner cannot wait for these
fields: `completion_tokens_per_second` / `eval_ms` describe a generation that has
ALREADY finished, and on a stream they only arrive on the last chunk. So the
spinner measures the live rate itself, from the deltas (`StreamPreview#live_rate`,
`doc/streaming_design.md`), and uses these keys for what it can honestly take
from the past: `recent_generation_rate` prefers `completion_tokens_per_second`,
then `completion_tokens / eval_ms`, and only then the harness's own request clock.
The server-measured number carries no `~`; the harness's own estimate does.

Two formatters of the same number: `format_rate` for prose (context.log, the
stats line, `/session` - a trailing `.0` is dropped) and `format_stable_rate` for
the spinner's redrawn column. Why the spinner needs its own: `doc/streaming_design.md`
("A rate column that does not move").
