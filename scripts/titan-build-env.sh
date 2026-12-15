# Milk-V Titan build environment. Source this, do not execute it.
#
#   source scripts/titan-build-env.sh
#
# The Titan's UltraRISC UR-DP1000 cores are buggy: an unguarded optimising build can crash
# the machine. These settings are what make builds survive on this board, so they are used
# for every Slint GUI project here, not just this one.
#
# Reference command line supplied by the project owner:
#
#   cargo clean; mitts clean; rm -rf ~/.cache/mitts ~/.local/share/mitts
#   unset CFLAGS CXXFLAGS
#   RUSTUP_TOOLCHAIN=nightly \
#   CLANGCC=clang CLANGCXX=clang++ \
#   SKIA_GN_COMMAND=/usr/bin/gn SKIA_NINJA_COMMAND=/usr/bin/ninja \
#   SKIA_GN_ARGS='extra_cflags_cc=["-I/usr/include/c++/16","-I/usr/include/c++/16/riscv64-redhat-linux","--target=riscv64-redhat-linux"]' \
#   BINDGEN_EXTRA_CLANG_ARGS="-std=c++20 -Wno-invalid-constexpr -I/usr/include/c++/16 -I/usr/include/c++/16/riscv64-redhat-linux" \
#   RUSTFLAGS="-C opt-level=1 -Z threads=1" \
#   time mitts +nightly build --release -j 8 \
#     --config 'profile.release.codegen-units=32' \
#     --config 'profile.release.lto=false' \
#     --manifest-path examples/wgpu_texture/Cargo.toml

# Nightly is required because `-Z threads=1` is a nightly-only flag. Use the *latest* nightly, not
# a dated pin: the milkv-titan-riscv skill's example text names nightly-2026-11-19, which is older
# than the installed `nightly` (rustc 1.102.0-nightly (fb83c26bd 2026-12-12)). `nightly` tracks the
# newest install, so it satisfies "latest" without a rebuild-per-date. Verify before shipping a
# release: `rustc +nightly --version` and record the hash in the docs.
export RUSTUP_TOOLCHAIN=nightly

# opt-level=1 and a single codegen thread per crate are the crash workaround. RUSTFLAGS
# overrides profile settings, so opt-level stays at 1 even for --release; that is intended.
export RUSTFLAGS="-C opt-level=1 -Z threads=1"

# C/C++ toolchain: system clang is 22.1.8 (Fedora, target riscv64-redhat-linux-gnu) and
# /usr/include/c++/16 is the newest libstdc++ header set on this board.
export CLANGCC=clang
export CLANGCXX=clang++

unset CFLAGS
unset CXXFLAGS

export SKIA_GN_COMMAND=/usr/bin/gn
export SKIA_NINJA_COMMAND=/usr/bin/ninja
export SKIA_GN_ARGS='extra_cflags_cc=["-I/usr/include/c++/16","-I/usr/include/c++/16/riscv64-redhat-linux","--target=riscv64-redhat-linux"]'
export BINDGEN_EXTRA_CLANG_ARGS="-std=c++20 -Wno-invalid-constexpr -I/usr/include/c++/16 -I/usr/include/c++/16/riscv64-redhat-linux"

# Parallelism: 8 jobs on the 8-core board, 32 codegen units, no LTO. LTO and low codegen-unit
# counts both increase the pressure on the buggy cores.
export MITTS_JOBS=8

# Linker. Note that RUSTFLAGS overrides the `rustflags` key in .cargo/config.toml rather than
# merging with it, so the wild arguments have to live here once RUSTFLAGS is set. The `linker`
# key in .cargo/config.toml is separate and still applies.
export RUSTFLAGS="$RUSTFLAGS -C link-arg=-B$HOME/.cargo/bin -C link-arg=-fuse-ld=wild"

case "$(uname -m)" in
riscv64) : ;;
*) echo "warning: this env is tuned for riscv64; $(uname -m) detected" >&2 ;;
esac
