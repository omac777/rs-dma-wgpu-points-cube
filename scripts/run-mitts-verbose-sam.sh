#!/usr/bin/env bash
# Run a mitts build with visible verbosity, and report progress to Jcode while it runs.
#
# Why this exists: mitts is quiet by default. It only prints a unit name when that unit's output
# is actually consumed, so a cold build of a Slint + wgpu dependency graph can go 30+ minutes with
# no line on stdout. That looks exactly like a hang. `-v` fixes it: -v logs every rustc command,
# cache hits, the compiler path in use, and the slowest units; -vv adds their environment and
# build-script output.
#
# Usage: scripts/run-mitts-verbose-sam.sh <logfile> <mitts subcommand> [args...]
# The subcommand comes first and this script appends -v after it, so never pass -v yourself.
# Progress is emitted as JCODE_PROGRESS lines, which the agent harness surfaces while the task
# runs, so the TUI shows movement instead of a bare elapsed-time counter.
set -uo pipefail

PROJECT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$PROJECT_DIR" || exit 1
export PATH="$HOME/.cargo/bin:$PATH"
# Same contract as scripts/run-gates-sam.sh: MITTS selects the tool binary, and it has to be an explicit
# variable because the PATH export above puts ~/.cargo/bin back in front of anything the caller set.
MITTS=${MITTS:-mitts}
command -v "$MITTS" >/dev/null 2>&1 || { echo "error: MITTS='$MITTS' not found or not executable" >&2; exit 2; }
set -a; . ./scripts/titan-build-env.sh; set +a

LOG=$1; shift

# mitts prints each rustc invocation only with -v, and that flag belongs AFTER the subcommand:
# `mitts test -v --all-targets`, never `mitts -v test`. The owner has made that trailing position a
# rule, so this wrapper takes the subcommand as its first argument, adds -v itself, and refuses any
# verbosity the caller placed before the subcommand. That makes the contract explicit: callers cannot
# get the placement wrong, and a wrong guess fails loudly instead of silently building the wrong
# thing. Everything after the subcommand is passed through untouched, including the `--` that
# separates libtest arguments and any mitts global flags that belong there.
SUB=${1:-}
case "$SUB" in
  "")
    echo "usage: $(basename "$0") <logfile> <mitts subcommand> [args...]" >&2
    exit 2 ;;
  -*)
    echo "error: expected a mitts subcommand, got '$SUB'." >&2
    echo "       Verbosity goes after the subcommand: 'mitts test -v', not 'mitts -v test'." >&2
    echo "       This wrapper adds -v itself, so do not pass it at all." >&2
    exit 2 ;;
esac
shift
REST=()
for a in "$@"; do
  case "$a" in
    -v | --verbose) ;; # dropped: this script puts verbosity in its one legal position
    *) REST+=("$a") ;;
  esac
done
CMD="$MITTS $SUB -v ${REST[*]-}"
MITTS_CMD=("$MITTS" "$SUB" -v ${REST[@]+"${REST[@]}"})

# The ramdisk recipe from ../rs-dma-workspace/notesBuildWithRamDisk.txt: build and scratch go to
# tmpfs, the cache stays on NVMe. MITTS_CACHE_DIR is deliberately not set, so it keeps its default
# of ~/.cache/mitts on the NVMe.
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-/mnt/rust-ramdisk/target}
export TMPDIR=${TMPDIR:-/mnt/rust-ramdisk/tmp}
mkdir -p "$CARGO_TARGET_DIR" "$TMPDIR"

{
  echo "=== $(date -Is) $CMD ==="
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
#
# The message must always contain something that changes. A real run of `mitts check -v` sat for
# ~20 minutes on the last few Slint units with zero rustc processes, no new unit lines, no log
# growth and a near-constant load average; a progress line built only from those fields repeats
# verbatim and reads as a stall. `t=${SECONDS}` is monotonic, so a quiet period still reports as
# alive, and the rustc/fresh counts are what actually distinguish idle-from-slow.
(
  while :; do
    sleep 20
    running=$(pgrep -c -f "rustc" 2>/dev/null || echo 0)
    units=$(find "$CARGO_TARGET_DIR" -name '*.rmeta' -newermt '-40 seconds' 2>/dev/null | wc -l)
    deps=$(ls "$CARGO_TARGET_DIR"/debug/deps 2>/dev/null | wc -l)
    loaded=$(awk '{print $1}' /proc/loadavg)
    bytes=$(wc -c < "$LOG" 2>/dev/null || echo 0)
    done_units=$(grep -c '\[mitts::check\] • ' "$LOG" 2>/dev/null || echo 0)
    # mitts' own CPU is the tiebreaker: it can legitimately hold a core while doing cache and
    # dependency work with no child rustc alive. `pgrep -x` matches the executable name exactly;
    # do not try to filter by command line here, because the subshell's positional parameters were
    # already shifted past the log path.
    mpid=$(pgrep -x mitts 2>/dev/null | head -1)
    mcpu=$(ps -o pcpu= -p "${mpid:-0}" 2>/dev/null | tr -d ' ')
    echo "--- [$(date +%H:%M:%S)] t=${SECONDS}s rustc=$running fresh_rmeta_40s=$units done_units=$done_units deps_entries=$deps load=$loaded mitts_cpu=$mcpu log=${bytes}B" >> "$LOG"
    printf 'JCODE_PROGRESS {"message":"%ss rustc=%s units=%s fresh=%s load=%s log=%sKB","percent":null}\n' \
      "$SECONDS" "$running" "$done_units" "$units" "$loaded" "$((bytes / 1024))"
  done
) &
WATCHER=$!
trap 'kill "$WATCHER" 2>/dev/null' EXIT

# Line-buffer through stdbuf so verbose output reaches the log as it happens instead of in one flush
# at the end. The -v placement is handled by the normalisation at the top of this script. The array
# form is what runs, so arguments keep their boundaries; $CMD is display only.
{ time stdbuf -oL -eL "${MITTS_CMD[@]}" ; } >> "$LOG" 2>&1
STATUS=$?

kill "$WATCHER" 2>/dev/null
trap - EXIT
echo "=== finished $(date -Is) exit=$STATUS ===" >> "$LOG"
echo "exit=$STATUS"
exit "$STATUS"
