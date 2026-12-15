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

run_stage() {
  name=$1; shift
  log=$SCRATCH/$name-sam.log
  # Print the command exactly as it will run, -v included and in its real position.
  say "--- $name: mitts $1 -v ${*:2} (log: $log)"
  start=$SECONDS
  # -v always, and always AFTER the subcommand: `mitts test -v`, never `mitts -v test`. Verbosity is
  # a per-subcommand flag in mitts, and the owner has made the trailing position a hard rule. Without
  # it mitts prints almost nothing until the very end, which on this board reads as a 30-minute hang.
  local sub=$1; shift
  mitts "$sub" -v "$@" > "$log" 2>&1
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
  # authoritative record of the driver is rustc's own command line, which `mitts test -v` prints.
  REL_LOG=$SCRATCH/release-sam.log
  if [ ! -s "$REL_LOG" ]; then
    say "    NO-GCC: VIOLATION, $REL_LOG is missing or empty, so the driver is unverified"
    NOGCC_RC=1
  else
    clang_n=$(grep -oE -- '-C linker=clang' "$REL_LOG" | wc -l)
    gcc_n=$(grep -oE -- '-C linker=(cc|gcc|g\+\+|x86_64.*gcc)' "$REL_LOG" | wc -l)
    drivers=$(grep -oE -- '-C linker=[a-z+-]*' "$REL_LOG" | sort | uniq -c | tr '\n' ' ')
    say "    rustc linker drivers in release build: ${drivers:-none seen}"
    if [ "$gcc_n" -gt 0 ]; then
      say "    NO-GCC: VIOLATION, $gcc_n gcc-driver invocation(s) present"
      NOGCC_RC=1
    elif [ "$clang_n" -eq 0 ]; then
      say "    NO-GCC: VIOLATION, no -C linker=clang found, so clang was not proven to be the driver"
      NOGCC_RC=1
    else
      say "    NO-GCC: clean, $clang_n -C linker=clang invocations, zero gcc/cc"
      NOGCC_RC=0
    fi
  fi
else
  say "--- linker proof: NO BINARY FOUND under $CARGO_TARGET_DIR/release"
  WILD_RC=1; NOGCC_RC=1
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

say "=== assertion summary: wild=$WILD_RC no-gcc=$NOGCC_RC cc=$CC_RC ==="
if [ "${WILD_RC:-1}" -ne 0 ] || [ "${NOGCC_RC:-1}" -ne 0 ] || [ "${CC_RC:-1}" -ne 0 ]; then
  say "GATES: LINKER ASSERTIONS FAILED"
  echo "PIPELINE_COMPLETE test=$TEST_RC clippy=$CLIPPY_RC release=$RELEASE_RC assertions=FAILED"
  exit 1
fi
say "GATES: all linker assertions passed"

say "=== pipeline done $(date -Is): test=$TEST_RC clippy=$CLIPPY_RC release=$RELEASE_RC ==="
echo "PIPELINE_COMPLETE test=$TEST_RC clippy=$CLIPPY_RC release=$RELEASE_RC"
