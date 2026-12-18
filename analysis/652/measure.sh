#!/usr/bin/env bash
# Resume cost, measured for issue #652 (the numbers and what they say: findings.md).
#
# Two questions, in order:
#   1. Where does the wall time of a start go? (boot probes)
#   2. What does RESTORING a saved run add on top of that? (resume variants)
#
# Every run is a real `bin/harness` in a scratch project dir over a SYNTHETIC
# saved run (make_fixture.rb), with /exit piped as its only input: it boots,
# restores and reaches the first prompt boundary without contacting an LLM.
# Nothing outside tmp/ is read or written.
#
# Wall time on this class of machine is noisy (process spawn alone is ~0.9 s and
# varies by 2x cold), so each variant is timed RUNS times and reported as
# min/median/max.   RUNS=5 analysis/652/measure.sh
#   VARIANTS="8-2000-2-1" analysis/652/measure.sh     # jobs-messages-mcp-sessions
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRATCH="${SCRATCH:-$ROOT/tmp/scratch/652/e2e}"
export LC_ALL=C
export BUNDLE_GEMFILE="$ROOT/Gemfile"
export HARNESS_ROOT="$ROOT"
mkdir -p "$SCRATCH"

now() { ruby -e 'print Process.clock_gettime(Process::CLOCK_MONOTONIC)'; }

elapsed() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.2f", b-a}'; }

# label command... - one timed line per probe, same launcher, no session work.
# Every probe runs in the scratch dir, so a probe can never touch the repo's own
# .harness state.
probe() {
  local label="$1"; shift
  local t0 t1
  t0=$(now)
  ( cd "$SCRATCH" && "$@" >"$SCRATCH/probe.log" 2>&1 )
  t1=$(now)
  printf '%-26s %6.2f s\n' "$label" "$(elapsed "$t0" "$t1")"
}

run_variant() {
  local jobs="$1" messages="$2" mcp="$3" clutter="$4" resume="$5"
  local dir="$SCRATCH/j${jobs}-m${messages}-x${mcp}-s${clutter}" uuid note samples=""
  for n in $(seq 1 "${RUNS:-3}"); do
    uuid=$(ruby "$ROOT/analysis/652/make_fixture.rb" "$dir" \
      --jobs "$jobs" --messages "$messages" --mcp "$mcp" --sessions "$clutter" 2>/dev/null)
    local t0 t1
    t0=$(now)
    if [ "$resume" = "yes" ]; then
      ( cd "$dir" && printf '/exit\n' | bash "$ROOT/bin/harness" --resume "$uuid" \
          --no-color >"$dir/run.log" 2>&1 )
    else
      ( cd "$dir" && printf '/exit\n' | bash "$ROOT/bin/harness" --no-color \
          >"$dir/run.log" 2>&1 )
    fi
    t1=$(now)
    samples="$samples $(elapsed "$t0" "$t1")"
  done
  # min / median / max of the samples, in one awk pass.
  stats=$(awk -v s="$samples" 'BEGIN {
    n = split(s, a, " ")
    for (i = 1; i <= n; i++)
      for (j = i + 1; j <= n; j++)
        if (a[j] + 0 < a[i] + 0) { t = a[i]; a[i] = a[j]; a[j] = t }
    printf "%.2f / %.2f / %.2f", a[1], a[int((n + 1) / 2)], a[n] }')
  note=$(grep -icE "mcp server .* connected" "$dir/run.log")
  printf 'resume=%-3s jobs=%-2s msgs=%-5s mcp=%-2s runs=%-3s  %-20s  mcp-connected=%s\n' \
    "$resume" "$jobs" "$messages" "$mcp" "$clutter" "$stats" "$note"
}

printf 'RUNS=%s\n' "${RUNS:-3}"
echo "== what a start costs when there is nothing to restore =="
probe "ruby -e nil"                ruby -e "nil"
probe "bundle exec ruby"           bundle exec ruby -e "nil"
probe "require harness"            bundle exec ruby -I "$ROOT/lib" -e "require 'harness'"
probe "harness --help"             bash "$ROOT/bin/harness" --help

echo
echo "== what a resume adds =="
run_variant 1 100 0 1 no
variants=(1-100-0-1 1-2000-0-1 4-2000-0-1 8-2000-0-1 8-2000-2-1 8-2000-0-30)
[ -n "${VARIANTS:-}" ] && read -r -a variants <<< "$VARIANTS"
for v in "${variants[@]}"; do
  IFS=- read -r j m x s <<< "$v"
  run_variant "$j" "$m" "$x" "$s" yes
done
