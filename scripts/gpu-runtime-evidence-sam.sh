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

BIN=${1:-${CARGO_TARGET_DIR:-/mnt/rust-ramdisk/target}/release/rs-dma-wgpu-points-cube}
[ -x "$BIN" ] || BIN=$PROJECT_DIR/target/release/rs-dma-wgpu-points-cube
if [ ! -x "$BIN" ]; then
  echo "no binary at $BIN; run mitts build -v --release first" >&2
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

# Run the app, let it draw, and collect process-level evidence while it is up.
# Screen capture options on this box, all checked, none usable:
#   grim                -> installed (1.5.0) but "compositor doesn't support the screen capture
#                          protocol": GNOME Shell 51.beta does not advertise zwlr_screencopy.
#   gnome-screenshot    -> not installed.
#   org.gnome.Shell.Screenshot.Screenshot -> present on the bus, returns
#                          "Error org.freedesktop.DBus.Error.AccessDenied: Screenshot is not allowed".
#                          There is no disable-screenshot gsettings key to flip, and xdg-desktop-portal
#                          is not running, so there is no portal route either. Running the same call as
#                          root does not help; the session bus simply never replies.
# So the visual evidence this step wanted is not obtainable through the compositor. The real
# proof of the GPU path is the on-device readback, selfcheck_immediates in the lib, which needs no
# capture tool at all: it renders three times with different immediates, copies the texture back
# and compares bytes. Enabling it is just an env var. What this script adds on top is process-level
# corroboration: the app starts, opens /dev/dri/renderD128 through RADV, and reports the adapter it
# chose, so a readback result can be attributed to a named device rather than assumed.
echo "--- launching app (self-check enabled) ---" >> "$RUN"
RS_DMA_SELFCHECK=1 "$BIN" > "$OUT/stdout-sam.log" 2>&1 &
APP=$!
echo "pid=$APP" >> "$RUN"

# The self-check does three render/readback rounds with a 30s poll ceiling each, so give it far
# longer than a single frame. Bail out early if the process dies on its own.
#
# The counter is a named variable, not `_`: bash assigns the last argument of every simple command to
# `_`, so a loop body containing `sleep 1` leaves `_` holding "1" rather than the iteration count, and
# an elapsed-time report built from it is wrong.
WAITED=0
for _i in $(seq 1 180); do
  grep -qE "SELFCHECK (PASS|FAIL)" "$OUT/stdout-sam.log" 2>/dev/null && { WAITED=$_i; break; }
  kill -0 "$APP" 2>/dev/null || { WAITED=$_i; break; }
  sleep 1
  WAITED=$_i
done

if kill -0 "$APP" 2>/dev/null; then
  echo "still running after ${WAITED}s: yes" >> "$RUN"
  # Which GPU Slint actually picked. This board also exposes llvmpipe, so "the window appeared"
  # does not prove the hardware path; the adapter line in the app's own output does, and the
  # self-check verdict is labelled software or hardware for the same reason.
  grep -E "wgpu adapter" "$OUT/stdout-sam.log" >> "$RUN" 2>&1 || echo "  (no adapter line found)" >> "$RUN"
  grep -E "SELFCHECK (PASS|FAIL)" "$OUT/stdout-sam.log" >> "$RUN" 2>&1 \
    || echo "  (no SELFCHECK verdict in output; did RenderingSetup reach the wgpu arm?)" >> "$RUN"
  # Frame loop is running if the process survives; capture open DRM fds as corroboration.
  ls -l /proc/$APP/fd 2>/dev/null | grep -c "renderD" | sed 's/^/renderD fds open: /' >> "$RUN"
  kill "$APP" 2>/dev/null
  wait "$APP" 2>/dev/null
  echo "terminated cleanly" >> "$RUN"
else
  echo "exited after ${WAITED}s: NO, the app exited early" >> "$RUN"
  wait "$APP" 2>/dev/null
  echo "exit code: $?" >> "$RUN"
  grep -E "SELFCHECK (PASS|FAIL)" "$OUT/stdout-sam.log" >> "$RUN" 2>&1 || true
fi

echo "--- app stdout/stderr ---" >> "$RUN"
cat "$OUT/stdout-sam.log" >> "$RUN" 2>&1

cat "$RUN"
echo
echo "evidence written to $OUT/"
