#!/usr/bin/env bash
# Run a mitts build with visible verbosity, and report progress to Jcode while it runs.
#
# Why this exists: mitts is quiet by default. It only prints a unit name when that unit's output
# is actually consumed, so a cold build of a Slint + wgpu dependency graph can go 30+ minutes with
# no line on stdout. That looks exactly like a hang. `-v` fixes it: -v logs every rustc command,
# cache hits, the compiler path in use, and the slowest units; -vv adds their environment and
# build-script output.
#
# Usage: scripts/run-mitts-verbose-sam.sh <logfile> <mitts args...>
# Progress is emitted as JCODE_PROGRESS lines, which the agent harness surfaces while the task
# runs, so the TUI shows movement instead of a bare elapsed-time counter.
set -uo pipefail

PROJECT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$PROJECT_DIR" || exit 1
export PATH="$HOME/.cargo/bin:$PATH"
set -a; . ./scripts/titan-build-env.sh; set +a

LOG=$1; shift

# The ramdisk recipe from ../rs-dma-workspace/notesBuildWithRamDisk.txt: build and scratch go to
# tmpfs, the cache stays on NVMe. MITTS_CACHE_DIR is deliberately not set, so it keeps its default
# of ~/.cache/mitts on the NVMe.
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-/mnt/rust-ramdisk/target}
export TMPDIR=${TMPDIR:-/mnt/rust-ramdisk/tmp}
mkdir -p "$CARGO_TARGET_DIR" "$TMPDIR"

{
  echo "=== $(date -Is) mitts $* ==="
  echo "toolchain   : $(rustc --version)"
  echo "target dir  : $CARGO_TARGET_DIR ($(df -h "$CARGO_TARGET_DIR" | awk 'NR==2{print $2" "$6}'))"
  echo "cache dir   : ${MITTS_CACHE_DIR:-$HOME/.cache/mitts} (default: NVMe, not tmpfs)"
  echo "RUSTFLAGS   : $RUSTFLAGS"
  echo "verbosity   : -v (every rustc command, cache hits, compiler path, slowest units)"
  echo
} > "$LOG"

# Watcher: every 20s, append a short status block to the log and emit a JCODE_PROGRESS line so the
# harness reports movement. Counts completed artefacts rather than trusting stdout, because the
# interesting signal on a cold build is "units finished", not "lines printed".
(
  while :; do
    sleep 20
    running=$(pgrep -c -f "rustc" 2>/dev/null || echo 0)
    units=$(find "$CARGO_TARGET_DIR" -name '*.rmeta' -newermt '-40 seconds' 2>/dev/null | wc -l)
    deps=$(ls "$CARGO_TARGET_DIR"/debug/deps 2>/dev/null | wc -l)
    loaded=$(awk '{print $1}' /proc/loadavg)
    bytes=$(wc -c < "$LOG" 2>/dev/null || echo 0)
    echo "--- [$(date +%H:%M:%S)] rustc=$running fresh_rmeta_40s=$units deps_entries=$deps load=$loaded log=${bytes}B" >> "$LOG"
    printf 'JCODE_PROGRESS {"message":"rustc=%s fresh=%s deps=%s load=%s log=%sKB","percent":null}\n' \
      "$running" "$units" "$deps" "$loaded" "$((bytes / 1024))"
  done
) &
WATCHER=$!
trap 'kill "$WATCHER" 2>/dev/null' EXIT

# Line-buffer through stdbuf so -v output reaches the log as it happens instead of in one flush at
# the end. `mitts -v` prints each rustc invocation, so this is what makes the build legible.
{ time stdbuf -oL -eL mitts -v "$@" ; } >> "$LOG" 2>&1
STATUS=$?

kill "$WATCHER" 2>/dev/null
trap - EXIT
echo "=== finished $(date -Is) exit=$STATUS ===" >> "$LOG"
echo "exit=$STATUS"
exit "$STATUS"
