#!/usr/bin/env bash
# Prove the toolchain policy on an actual release binary and the build logs that produced it.
#
# Split out from run-gates-sam.sh so the proof can be run on its own, after the fact, against
# whatever logs a build left behind. Every check fails closed: a missing log or a missing binary is
# a VIOLATION, never a silent pass, because a broken check and a clean one otherwise look identical.
#
# Usage: scripts/linker-proof-sam.sh [log-dir]      default: ~/.jcode/scratch
set -uo pipefail

PROJECT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRATCH=${1:-${HOME}/.jcode/scratch}
BIN_NAME=rs-dma-wgpu-points-cube

say() { echo "$@"; }

RC_ALL=0
fail() { say "    $1: VIOLATION, $2"; RC_ALL=1; }
pass() { say "    $1: $2"; }

# --- locate the binary: ramdisk target first, then the in-tree one ------------------------------
BIN=""
for d in "${CARGO_TARGET_DIR:-/mnt/rust-ramdisk/target}/release" "$PROJECT_DIR/target/release"; do
  if [ -x "$d/$BIN_NAME" ]; then BIN=$d/$BIN_NAME; break; fi
done

if [ -z "$BIN" ]; then
  fail "BINARY" "no $BIN_NAME under the ramdisk release dir or $PROJECT_DIR/target/release"
else
  say "--- artifact: $BIN ($(stat -c %s "$BIN") bytes, mtime $(date -R -r "$BIN" 2>/dev/null))"

  # --- 1. wild linker, proven from the ELF itself ------------------------------------------------
  comment=$(readelf -p .comment "$BIN" 2>/dev/null | tr -d '\0')
  if echo "$comment" | grep -q "Linker: Wild"; then
    pass WILD "confirmed: $(echo "$comment" | grep -o 'Linker: Wild [0-9.]*' | head -1)"
  else
    fail WILD "absent from .comment -> the link did not go through wild"
  fi

  # ELF class/machine, so a host-arch or wasm mix-up cannot hide behind a green run.
  elf=$(readelf -h "$BIN" 2>/dev/null | awk -F: '/Class:|Machine:/ {gsub(/^[ \t]+/,"",$2); printf "%s ", $2}')
  say "    ELF: ${elf:-unreadable}"
  case "${elf:-}" in
    *ELF64*RISC-V*) pass ARCH "riscv64 ELF64" ;;
    *) fail ARCH "expected riscv64 ELF64, got '${elf:-unreadable}'" ;;
  esac

  nsec=$(readelf -S "$BIN" 2>/dev/null | grep -cE "\.debug_|\.symtab")
  say "    debug/symtab sections: $nsec (the mitts linker strips these; wild keeps them)"

  # --- 2. freshness: the proof must be about the artifact this build produced --------------------
  # A cached build can leave an older binary in place, and .comment on a stale file would prove the
  # wrong thing entirely. Compare mtime against every input the release target depends on.
  stale=$(find "$PROJECT_DIR/rust" "$PROJECT_DIR/Cargo.toml" "$PROJECT_DIR/Cargo.lock" \
    "$PROJECT_DIR/.cargo/config.toml" -type f -newer "$BIN" 2>/dev/null | head -3 | tr '\n' ' ')
  if [ -n "$stale" ]; then
    fail FRESH "binary predates its inputs ($stale) -> linker proof describes a stale artifact"
  else
    pass FRESH "not older than any source, manifest, lockfile or cargo config"
  fi
fi

# --- 3. no gcc, from rustc's own command lines ---------------------------------------------------
# clang adds no .comment entry of its own and the GCC lines in .comment come from Fedora crt objects
# that clang links unchanged, so .comment can neither prove clang nor disprove gcc. The authoritative
# record is the rustc invocation that `mitts <subcommand> -v` prints.
#
# All stage logs are searched, not just the release one: a release build whose dependencies are all
# cache hits relinks nothing and can legitimately contain no `-C linker=` line at all. Calling that a
# gcc violation would be wrong in the other direction, while test and clippy compile the same graph
# under the same config and so carry the driver evidence.
LOGS=()
for f in "$SCRATCH/test-sam.log" "$SCRATCH/clippy-sam.log" "$SCRATCH/release-sam.log"; do
  [ -s "$f" ] && LOGS+=("$f")
done
if [ ${#LOGS[@]} -eq 0 ]; then
  fail NO-GCC "no verbose stage log in $SCRATCH, so the link driver is unverified"
else
  say "--- driver evidence: ${LOGS[*]##*/}"
  clang_n=$(grep -ohE -- '-C linker=clang' "${LOGS[@]}" 2>/dev/null | wc -l)
  gcc_n=$(grep -ohE -- '-C linker=(cc|gcc|g\+\+)' "${LOGS[@]}" 2>/dev/null | wc -l)
  # The character-class form also catches a path-valued linker, e.g. the `-C linker=/…/.cargo/bin/mitts`
  # that mitts picks when no project config overrides it.
  drivers=$(grep -ohE -- '-C linker=[^ `"]+' "${LOGS[@]}" 2>/dev/null | sort | uniq -c | tr '\n' ' ')
  wild_n=$(grep -ohE -- '-fuse-ld=wild' "${LOGS[@]}" 2>/dev/null | wc -l)
  say "    drivers seen: ${drivers:-none}"
  say "    -C linker=clang=$clang_n  gcc-family=$gcc_n  -fuse-ld=wild=$wild_n"
  if [ "$gcc_n" -gt 0 ]; then
    fail NO-GCC "$gcc_n gcc/cc/g++ driver invocation(s) present"
  elif [ "$clang_n" -eq 0 ]; then
    fail NO-GCC "no -C linker=clang in any stage log, so clang was never proven to be the driver"
  else
    pass NO-GCC "clean: $clang_n -C linker=clang invocations, zero gcc-family drivers"
  fi
  if [ "$wild_n" -eq 0 ]; then
    fail WILD-FLAG "no -fuse-ld=wild in any rustc invocation, so wild was not requested by rustc"
  else
    pass WILD-FLAG "-fuse-ld=wild present in $wild_n invocation(s)"
  fi
fi

# --- 4. the C/C++ side too ----------------------------------------------------------------------
# One combined variable, so a CXX=gcc cannot slip past a check that only ever looked at CC=.
cc_lines=$(grep -ohE "(^| )(CC|CXX)=[a-zA-Z+]+" "${LOGS[@]}" 2>/dev/null | tr -d ' ' | sort -u | tr '\n' ' ')
say "    CC/CXX values in -v output: ${cc_lines:-none (build-script env needs -vv)}"
if echo " $cc_lines " | grep -qE " (CC|CXX)=(gcc|g\+\+|cc)( |$)"; then
  fail CC "a gcc-family compiler reached a build script: $cc_lines"
else
  pass CC "no gcc-family CC/CXX observed${cc_lines:+ ($cc_lines)}"
fi

say "=== linker proof: $([ $RC_ALL -eq 0 ] && echo PASS || echo FAILED) ==="
exit $RC_ALL
