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
  say "--- $name: mitts $* (log: $log)"
  start=$SECONDS
  # -v always. Without it mitts prints almost nothing until the very end.
  mitts -v "$@" > "$log" 2>&1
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

# Prove wild is actually in the loop rather than silently falling back to bfd. Read the binary out
# of wherever it landed: with CARGO_TARGET_DIR on the ramdisk it is there, not in ./target.
BIN=$(find "$CARGO_TARGET_DIR"/release -maxdepth 1 -name wgpu_points_cube -type f 2>/dev/null | head -1)
if [ -n "${BIN:-}" ]; then
  say "--- linker proof: $BIN ($(stat -c %s "$BIN") bytes)"
  readelf -p .comment "$BIN" 2>/dev/null | head -8 | tee -a "$SUMMARY"
  # Not `| xargs say`: xargs spawns a child shell that cannot see a bash function.
  nsec=$(readelf -S "$BIN" 2>/dev/null | grep -cE "\.debug_|\.symtab")
  say "    debug/symtab sections: $nsec"
else
  say "--- linker proof: NO BINARY FOUND under $CARGO_TARGET_DIR/release"
fi

say "=== pipeline done $(date -Is): test=$TEST_RC clippy=$CLIPPY_RC release=$RELEASE_RC ==="
echo "PIPELINE_COMPLETE test=$TEST_RC clippy=$CLIPPY_RC release=$RELEASE_RC"
