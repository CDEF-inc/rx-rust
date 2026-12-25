#!/bin/bash
# Builds a no_std Rust staticlib for the RX target of RX_CPU (stage1 rustc
# with its prebuilt core, stage0 cargo), links it with a GCC-compiled C
# driver and libgcc, and runs it on QEMU.
#
#   run-rust-test.sh [CRATE_DIR]   (default test/rust/core-smoke; the crate
#                                   has main.c next to Cargo.toml)
# PROFILE=dev|release (default release). RX_CPU picks the CPU model and the
# target (see cpu.sh; default rxv1-none-elf on QEMU's rx62n). RX_LD is the linker (default
# build/llvm's ld.lld).
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/scripts/cpu.sh"
crate=$(realpath "${1:-$root/test/rust/core-smoke}")
profile=${PROFILE:-release}
G=$root/gnu/install/bin
host=x86_64-unknown-linux-gnu
stage1=$root/rust/build/$host/stage1
cargo=$root/rust/build/$host/stage0/bin/cargo
target_dir=$root/build/rust-test/${RX_CPU:-default}
GCCFLAGS="-mcpu=rx600 -m64bit-doubles"
libgcc=$("$G/rx-elf-gcc" $GCCFLAGS -print-libgcc-file-name)

export RUSTC=$stage1/bin/rustc
export RUSTFLAGS=${RUST_CPU_FLAGS:-}
[ -n "$RUSTFLAGS" ] || unset RUSTFLAGS
export PATH=$G:$PATH
(cd "$crate" && "$cargo" build --profile "$profile" --target "$RUST_TARGET" \
  --target-dir "$target_dir")

dir=$target_dir/$RUST_TARGET/$([ "$profile" = dev ] && echo debug || echo "$profile")
# The crates share the target directory: pick this crate's library.
name=$(sed -n 's/^name = "\(.*\)"/\1/p' "$crate/Cargo.toml" | head -1)
lib=$dir/lib${name//-/_}.a

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$G/rx-elf-as" -o "$tmp/start.o" "$root/scripts/rx-start.s"
"$G/rx-elf-gcc" $GCCFLAGS -O2 -c "$crate/main.c" -o "$tmp/main.o"
"${RX_LD:-$root/build/llvm/bin/ld.lld}" -T "$root/scripts/rx-qemu.ld" --gc-sections -o "$tmp/t.elf" \
  "$tmp/start.o" "$tmp/main.o" "$lib" "$libgcc" 2>/dev/null
"$G/rx-elf-size" "$tmp/t.elf"
bash "$root/scripts/qemu-run.sh" "$tmp/t.elf" "rust-$profile"
