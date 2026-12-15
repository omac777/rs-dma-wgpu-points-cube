# Milk-V Titan Slint MCP debug/automation environment. Source this, do not execute it.
#
#   source scripts/titan-mcp-env.sh
#   mitts +nightly build --release -j 8 \
#     --config 'profile.release.codegen-units=32' \
#     --config 'profile.release.lto=false' \
#     --features slint/mcp \
#     --target-dir "$HOME/.jcode/scratch/target-mcp-sam"
#
# THIS IS THE DEBUG BASELINE, NOT THE SHIPPING BUILD. The MCP-enabled binary exists so the GUI
# can be driven and inspected with Slint's own MCP server. Never ship or hand off a release
# binary built with slint/mcp: it embeds a server that lets an external process introspect and
# control the UI. The plain scripts/titan-build-env.sh line is the one that produces the
# artefact we commit and document.
#
# Build these artefacts into a target directory OUTSIDE the workspace root. Mitts' fast build
# lock hashes every non-.rs file under the root except directories literally named
# target/.git/.mitts/.cargo, so sibling target trees make every later invocation slow.
#
#   RUST_MIN_STACK=16777216   the MCP server runs introspection on a thread; the default 8 MiB
#                             stack overflows while walking the element tree.
#   SLINT_EMIT_DEBUG_INFO=1   read by the Slint compiler (internal/compiler/lib.rs) and by
#                             slint-build (it emits rerun-if-env-changed for it). Without it the
#                             ElementHandle / ElementQuery API cannot see element ids or
#                             testable properties at all.
#   SLINT_BACKEND=headless-skia  parsed by i-slint-backend-selector as split_once('-'), so
#                             backend="headless" renderer="skia". The headless backend renders
#                             off-screen, which is what makes automated capture possible.
#   --features slint/mcp      slint/mcp -> i-slint-backend-selector/mcp ->
#                             ["renderer-software", "i-slint-backend-testing/mcp"]. The selector
#                             then calls i_slint_backend_testing::mcp_server::init().
#
# RUSTFLAGS set here REPLACES the rustflags key in .cargo/config.toml rather than merging with it,
# so anything config.toml contributes through rustflags has to be repeated here. That is the -B flag
# in particular: clang only accepts -fuse-ld=wild if it can find ld.wild, which lives in
# ~/.cargo/bin. Measured three ways with a throwaway C file: PATH containing that directory works
# without -B, PATH without it fails with "invalid linker name in argument '-fuse-ld=wild'", and -B
# makes it work again with PATH missing the directory. This script does not touch PATH, and
# sourcing titan-build-env.sh does not help because the assignment below discards the -B that script
# appended, so it has to be restated here.

# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]:-$0}")/titan-build-env.sh"

export RUST_MIN_STACK=16777216
export SLINT_EMIT_DEBUG_INFO=1
export SLINT_BACKEND=headless-skia
# No -C linker here on purpose. clang is selected by the `linker` key in .cargo/config.toml, which
# is unaffected by RUSTFLAGS precedence, and repeating it in RUSTFLAGS only adds a reason for the
# dependency units to be rebuilt.
export RUSTFLAGS="-C opt-level=1 -Z threads=1 -C link-arg=-B$HOME/.cargo/bin -C link-arg=-fuse-ld=wild"

# Keep MCP artefacts out of the workspace so they cannot slow later builds or be mistaken for
# the shipped binary. Mitts' fast build lock scans the workspace root, and --target-dir does
# not remove that cost, so the tree has to live outside the root entirely.
export MITTS_MCP_TARGET_DIR="${MITTS_MCP_TARGET_DIR:-$HOME/.jcode/scratch/target-mcp-sam}"
