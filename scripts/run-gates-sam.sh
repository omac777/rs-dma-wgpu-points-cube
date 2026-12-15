#!/usr/bin/env bash
# Run every remaining native gate in sequence, without anyone babysitting the gaps.
#
# Stages: test -> clippy -> release build -> wild-linker proof. Each stage logs separately so a
# failure names itself, and progress is emitted as JCODE_PROGRESS lines so the TUI shows movement
# during the long quiet parts (a cold Slint build on this board sat ~20 minutes with no rustc
# children while mitts did its own cache work, which looked exactly like a hang).
#
# It deliberately waits for any in-flight mitts to exit first: mitts takes target/.mitts-run.lock,
# and starting a second invocation against the same target dir while one is running just blocks.
#
# Mitts verbosity always goes AFTER the subcommand in this project: `mitts test -v`, never
# `mitts -v test`. run_stage enforces the order for every stage it runs.
set -uo pipefail

PROJECT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$PROJECT_DIR" || exit 1
export PATH="$HOME/.cargo/bin:$PATH"
# MITTS names the tool binary for every stage below. It defaults to whatever `mitts` resolves to on
# PATH, normally ~/.cargo/bin/mitts. Set it to gate against a locally built binary without touching the
# installed one, for example while testing a mitts patch:
#   MITTS=/home/fedora/mitts/target/release/mitts scripts/run-gates-sam.sh
# An explicit variable is required rather than a PATH prefix, because the export above re-puts
# ~/.cargo/bin first and silently discards whatever the caller had, so a PATH-only override would run
# an unintended tool while still printing as if it had succeeded.
MITTS=${MITTS:-mitts}
command -v "$MITTS" >/dev/null 2>&1 || { echo "error: MITTS='$MITTS' not found or not executable" >&2; exit 2; }
set -a; . ./scripts/titan-build-env.sh; set +a
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-/mnt/rust-ramdisk/target}
export TMPDIR=${TMPDIR:-/mnt/rust-ramdisk/tmp}

SCRATCH=/home/fedora/.jcode/scratch
SUMMARY=$SCRATCH/gates-sam.log
: > "$SUMMARY"

say() { echo "$@" | tee -a "$SUMMARY"; }

# Wait for the check run to release the target dir.
for i in $(seq 1 240); do
  pgrep -x mitts >/dev/null || break
  sleep 10
done
say "=== pipeline start $(date -Is), mitts idle ==="
say "=== tool: $MITTS ($("$MITTS" --version 2>/dev/null | head -1)) ==="

run_stage() {
  name=$1; shift
  log=$SCRATCH/$name-sam.log
  # Print the command exactly as it will run, -v included and in its real position.
  say "--- $name: $MITTS $1 -v ${*:2} (log: $log)"
  start=$SECONDS
  # -v always, and always AFTER the subcommand: `mitts test -v`, never `mitts -v test`. Verbosity is
  # a per-subcommand flag in mitts, and the owner has made the trailing position a hard rule. Without
  # it mitts prints almost nothing until the very end, which on this board reads as a 30-minute hang.
  local sub=$1; shift
  "$MITTS" "$sub" -v "$@" > "$log" 2>&1
  rc=$?
  dur=$((SECONDS - start))
  errs=$(grep -cE '^error' "$log" 2>/dev/null || echo 0)
  warns=$(grep -cE '^warning' "$log" 2>/dev/null || echo 0)
  verdict=$(sed -e 's/\x1b\[[0-9;]*m//g' "$log" | grep -E "profile completed|failed in" | tail -1 | tr -s ' ')
  say "    $name -> rc=$rc ${dur}s errors=$errs warnings=$warns |$verdict"
  printf 'JCODE_PROGRESS {"message":"%s rc=%s %ss errs=%s","percent":null}\n' "$name" "$rc" "$dur" "$errs"
  LAST_RC=$rc
  return $rc
}

# Tests link a real binary, which check never does. --test-threads=1 matches the Slint tree's
# convention and keeps the i-slint-backend-testing OnceCell from being initialised twice at once.
run_stage test test --all-targets -j 8 -- --test-threads=1
TEST_RC=$LAST_RC

run_stage clippy clippy --all-targets -j 8
CLIPPY_RC=$LAST_RC

run_stage release build --release -j 8
RELEASE_RC=$LAST_RC

# Prove wild is in the loop and that no gcc survived anywhere. Read the binary out of wherever it
# landed: with CARGO_TARGET_DIR on the ramdisk it is there, not in ./target.
BIN=$(find "$CARGO_TARGET_DIR"/release -maxdepth 1 -name rs-dma-wgpu-points-cube -type f 2>/dev/null | head -1)
if [ -n "${BIN:-}" ]; then
  say "--- linker proof: $BIN ($(stat -c %s "$BIN") bytes)"
  readelf -p .comment "$BIN" 2>/dev/null | head -8 | tee -a "$SUMMARY"
  # Not `| xargs say`: xargs spawns a child shell that cannot see a bash function.
  nsec=$(readelf -S "$BIN" 2>/dev/null | grep -cE "\.debug_|\.symtab")
  say "    debug/symtab sections: $nsec"

  # Owner directive: no gcc anywhere. Assert it, and fail closed: an empty grep must never read as
  # a pass, because that is how a broken check looks identical to a clean one.
  if readelf -p .comment "$BIN" 2>/dev/null | grep -q "Linker: Wild"; then
    say "    WILD: confirmed in .comment"
    WILD_RC=0
  else
    say "    WILD: VIOLATION, absent from .comment -> the build fell back to another linker"
    WILD_RC=1
  fi
  # clang adds no .comment entry of its own, and the GCC lines there come from the Fedora crt
  # objects that clang links unchanged, so .comment can neither prove clang nor disprove gcc. The
  # authoritative record of the driver is rustc's own command line, which `mitts <subcommand> -v`
  # prints. Search every stage log, not just the release one: a release build whose dependencies are
  # all cache hits relinks nothing and can legitimately contain no `-C linker=` line at all, and
  # treating that as a gcc violation would be wrong in the other direction. test and clippy compile
  # the same graph under the same config, so they carry the driver evidence.
  REL_LOG=$SCRATCH/release-sam.log
  DRIVER_LOGS="$SCRATCH/test-sam.log $SCRATCH/clippy-sam.log $REL_LOG"
  existing=$(for f in $DRIVER_LOGS; do [ -s "$f" ] && echo "$f"; done)
  if [ -z "$existing" ]; then
    say "    NO-GCC: VIOLATION, no stage log has content, so the driver is unverified"
    NOGCC_RC=1
  else
    clang_n=$(grep -ohE -- '-C linker=clang' $existing 2>/dev/null | wc -l)
    gcc_n=$(grep -ohE -- '-C linker=(cc|gcc|g\+\+)' $existing 2>/dev/null | wc -l)
    drivers=$(grep -ohE -- '-C linker=[^ `"]+' $existing 2>/dev/null | sort | uniq -c | tr '\n' ' ')
    rel_lines=$(grep -ohE -- '-C linker=[^ `"]+' "$REL_LOG" 2>/dev/null | wc -l)
    say "    rustc linker drivers across stage logs: ${drivers:-none seen}"
    say "    release-stage link lines: $rel_lines (zero is possible when every unit is a cache hit)"
    if [ "$gcc_n" -gt 0 ]; then
      say "    NO-GCC: VIOLATION, $gcc_n gcc-driver invocation(s) present"
      NOGCC_RC=1
    elif [ "$clang_n" -eq 0 ]; then
      say "    NO-GCC: VIOLATION, no -C linker=clang in any stage log, so clang was never proven"
      NOGCC_RC=1
    else
      say "    NO-GCC: clean, $clang_n -C linker=clang invocations, zero gcc/cc"
      NOGCC_RC=0
    fi
  fi

  # A cached release build can leave an older binary in place, and .comment on a stale artifact would
  # prove the wrong thing. Compare against the newest input the build depends on.
  newest_src=$(find "$PROJECT_DIR/rust" "$PROJECT_DIR/Cargo.toml" "$PROJECT_DIR/.cargo/config.toml" \
    -newer "$BIN" -type f 2>/dev/null | head -3 | tr '\n' ' ')
  if [ -n "$newest_src" ]; then
    say "    FRESHNESS: VIOLATION, binary predates $newest_src -> the linker proof is about a stale artifact"
    FRESH_RC=1
  else
    say "    FRESHNESS: binary is not older than any source, config or manifest input"
    FRESH_RC=0
  fi
  arch=$(readelf -h "$BIN" 2>/dev/null | awk -F: '/Machine|Class/ {gsub(/^[ \t]+/,"",$2); printf "%s ", $2}')
  say "    ELF: ${arch:-unknown}"
else
  say "--- linker proof: NO BINARY FOUND under $CARGO_TARGET_DIR/release"
  WILD_RC=1; NOGCC_RC=1; FRESH_RC=1
fi

# Any C/C++ compiled by a build script must also be clang, not gcc.
cc_lines=$(grep -ohE "(^| )CC=[a-z+]+" "$SCRATCH/release-sam.log" "$SCRATCH/clippy-sam.log" 2>/dev/null | sort -u | tr '\n' ' ')
say "    CC= values observed in build output: ${cc_lines:-none in -v output (needs -vv)}"
if echo "$cc_lines" | grep -qE "CC=(gcc|g\+\+|cc)\b"; then
  say "    CC: VIOLATION, a gcc-family CC reached a build script"
  CC_RC=1
else
  CC_RC=0
fi

say "=== assertion summary: wild=$WILD_RC no-gcc=$NOGCC_RC cc=$CC_RC freshness=$FRESH_RC ==="
if [ "${WILD_RC:-1}" -ne 0 ] || [ "${NOGCC_RC:-1}" -ne 0 ] || [ "${CC_RC:-1}" -ne 0 ] || [ "${FRESH_RC:-1}" -ne 0 ]; then
  say "GATES: LINKER ASSERTIONS FAILED"
  echo "PIPELINE_COMPLETE test=$TEST_RC clippy=$CLIPPY_RC release=$RELEASE_RC assertions=FAILED"
  exit 1
fi
say "GATES: all linker assertions passed"

say "=== pipeline done $(date -Is): test=$TEST_RC clippy=$CLIPPY_RC release=$RELEASE_RC ==="
echo "PIPELINE_COMPLETE test=$TEST_RC clippy=$CLIPPY_RC release=$RELEASE_RC"
