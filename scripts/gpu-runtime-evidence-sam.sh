#!/usr/bin/env bash
# Produce GPU runtime evidence for the wgpu points cube on the Milk-V Titan.
#
# Why a script: "it compiled" proves nothing about the GPU path. `mitts check` type-checks and never
# links, and the immediate-data feature (Features::IMMEDIATES) is resolved at device-creation time,
# so a build can be perfectly green and still fail the moment wgpu asks RADV for immediates. This
# captures the evidence that the Vulkan/RADV path really runs.
#
# Usage: scripts/gpu-runtime-evidence-sam.sh [path-to-binary]
set -uo pipefail

PROJECT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export PATH="$HOME/.cargo/bin:$PATH"

BIN=${1:-${CARGO_TARGET_DIR:-/mnt/rust-ramdisk/target}/release/wgpu_points_cube}
[ -x "$BIN" ] || BIN=$PROJECT_DIR/target/release/wgpu_points_cube
if [ ! -x "$BIN" ]; then
  echo "no binary at $BIN; run mitts -v build --release first" >&2
  exit 1
fi

OUT=$PROJECT_DIR/evidence-sam
mkdir -p "$OUT"
RUN=$OUT/run-sam.log

# Wayland is required: the backend is chosen by require_wgpu_30, and Slint's windowing needs a
# compositor. These are the values the running GNOME session actually exports.
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
export WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-wayland-0}
export XDG_SESSION_TYPE=${XDG_SESSION_TYPE:-wayland}

{
  echo "=== GPU runtime evidence $(date -Is) ==="
  echo "binary      : $BIN ($(stat -c %s "$BIN") bytes)"
  echo "toolchain   : $(rustc +nightly --version)"
  echo "session     : $XDG_SESSION_TYPE $WAYLAND_DISPLAY runtime=$XDG_RUNTIME_DIR"
  echo "render node : $(ls -l /dev/dri/renderD128 2>&1)"
  echo "group       : $(id -nG)"
  echo
  echo "--- linker proof: readelf -p .comment ---"
  readelf -p .comment "$BIN" 2>&1 | head -10
  echo
  echo "--- debug info survived linking (mitts linker would have stripped it) ---"
  readelf -S "$BIN" 2>/dev/null | grep -cE "\.debug_|\.symtab" | sed 's/^/sections: /'
  echo
  echo "--- ELF architecture ---"
  readelf -h "$BIN" 2>/dev/null | grep -E "Machine|Type:"
  echo
  echo "--- Vulkan device and features ---"
  timeout 60 vulkaninfo --summary 2>&1 | grep -E "deviceName|driverID|apiVersion|deviceType" | head -8
} > "$RUN" 2>&1

# Run the app, let it draw, and capture the screen while it is up. Screenshot capability here is
# GNOME Shell's DBus API; grim and gnome-screenshot are not installed on this box.
echo "--- launching app ---" >> "$RUN"
"$BIN" > "$OUT/stdout-sam.log" 2>&1 &
APP=$!
echo "pid=$APP" >> "$RUN"

sleep 6
if kill -0 "$APP" 2>/dev/null; then
  echo "alive after 6s: yes" >> "$RUN"
  timeout 30 gdbus call --session \
    --dest org.gnome.Shell.Screenshot \
    --object-path /org/gnome/Shell/Screenshot \
    --method org.gnome.Shell.Screenshot.Screenshot \
    false false "$OUT/screenshot-sam.png" >> "$RUN" 2>&1
  sleep 2
  ls -l "$OUT/screenshot-sam.png" >> "$RUN" 2>&1
  # Non-black pixels in the texture area would be the strong proof; this at least records whether
  # the capture exists for a human to look at.
  timeout 60 identify -verbose "$OUT/screenshot-sam.png" 2>/dev/null | grep -E "^Geometry|Mean:" | head -4 >> "$RUN" 2>&1
  kill "$APP" 2>/dev/null
  wait "$APP" 2>/dev/null
  echo "terminated cleanly" >> "$RUN"
else
  echo "alive after 6s: NO - the app exited early" >> "$RUN"
  wait "$APP" 2>/dev/null
  echo "exit code: $?" >> "$RUN"
fi

echo "--- app stdout/stderr ---" >> "$RUN"
cat "$OUT/stdout-sam.log" >> "$RUN" 2>&1

cat "$RUN"
echo
echo "evidence written to $OUT/"
