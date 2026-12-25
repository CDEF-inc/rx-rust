#!/bin/bash
# Builds a Rust-only rx-rt application (stage1 rustc, stage0 cargo, the
# crate's .cargo/config.toml), turns it into a 512 KB code-flash image and
# boots it on QEMU (the gdbsim board) from the reset vector. SCI0 output is
# printed; the result variables (`checks`, `failures`, `first_failure`,
# `finished`) are read through the QEMU monitor.
#
#   run-rust-rom.sh [CRATE_DIR]    (default test/rust/qemu-demo)
# PROFILE=dev|release (default release), RUN_SECONDS (default 3). RX_CPU
# picks the CPU model and the target (see cpu.sh; it replaces the target and
# the rustflags of the crate's .cargo/config.toml, which are for QEMU's
# default rx62n). RX_TARGET builds for another target (with RX_CPU's
# flags), e.g. the deprecated rx-none-elf. BUILD_STD=1 builds core from
# source (-Zbuild-std) instead of linking the sysroot's prebuilt one: for
# flags that change how core's code behaves, such as flush-denormals. RUST_EXTRA_FLAGS adds rustc flags (with RX_CPU),
# e.g. "-C target-feature=+flush-denormals", in a separate target
# directory. QEMU and QEMU_FLAGS as in qemu-run.sh. TOOLCHAIN=DIR uses an
# unpacked dist-toolchain.sh archive instead of the builds in this tree:
# its rustc, cargo, rx-elf-* tools and qemu-system-rx (check-dist.sh).
# NO_BOOTSTRAP=1 builds as a user of the stable toolchain does: without
# RUSTC_BOOTSTRAP (and without BUILD_STD).
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/scripts/cpu.sh"
crate=$(realpath "${1:-$root/test/rust/qemu-demo}")
profile=${PROFILE:-release}
G=$root/gnu/install/bin
host=x86_64-unknown-linux-gnu
cargo=$root/rust/build/$host/stage0/bin/cargo
rustc=$root/rust/build/$host/stage1/bin/rustc
target_dir=$root/build/rust-rom/${TOOLCHAIN:+dist-}${NO_BOOTSTRAP:+stable-}${BUILD_STD:+std-}${RX_CPU:-default}${RUST_EXTRA_FLAGS:+-$(echo "$RUST_EXTRA_FLAGS" | md5sum | cut -c1-8)}
if [ -n "${TOOLCHAIN:-}" ]; then
  G=$TOOLCHAIN/bin cargo=$TOOLCHAIN/bin/cargo rustc=$TOOLCHAIN/bin/rustc
  : "${QEMU:=$TOOLCHAIN/bin/qemu-system-rx}"
fi
if [ -z "${QEMU:-}" ]; then
  QEMU=$root/../qemu/build/qemu-system-rx
  [ -x "$QEMU" ] || QEMU=qemu-system-rx
fi

export RUSTC=$rustc
if [ -n "${NO_BOOTSTRAP:-}" ]; then
  unset RUSTC_BOOTSTRAP
else
  export RUSTC_BOOTSTRAP=1
fi
export PATH=$G:$PATH
if [ -n "${RUST_EXTRA_FLAGS:-}${RX_TARGET:-}" ] && [ -z "${RX_CPU:-}" ]; then
  echo "RUST_EXTRA_FLAGS and RX_TARGET need RX_CPU" >&2
  exit 2
fi
build=(--profile "$profile" --target-dir "$target_dir")
if [ -n "${RX_CPU:-}" ]; then
  # The crate's rustflags are for its own target, so give the linker script
  # too.
  export RUSTFLAGS="-C link-arg=-Tlink.x ${RUST_CPU_FLAGS:-} ${RUST_EXTRA_FLAGS:-}"
  build+=(--target "$RUST_TARGET")
  target=$RUST_TARGET
else
  target=$(sed -n 's/^target = "\(.*\)"/\1/p' "$crate/.cargo/config.toml" | head -1)
fi
[ -z "${BUILD_STD:-}" ] || build+=(-Zbuild-std=core -Zbuild-std-features=compiler-builtins-mem)
(cd "$crate" && "$cargo" build "${build[@]}")

name=$(sed -n 's/^name = "\(.*\)"/\1/p' "$crate/Cargo.toml" | head -1)
elf=$target_dir/$target/$([ "$profile" = dev ] && echo debug || echo "$profile")/$name
"$G/rx-elf-size" -A "$elf" | awk '$2 != 0 && $1 !~ /^\.debug/'

tmp=$(mktemp -d)
# QEMU on Windows takes Windows paths, also in file:.
qtmp=$tmp; command -v cygpath > /dev/null && qtmp=$(cygpath -m "$tmp")
trap 'rm -rf "$tmp"' EXIT
"$G/rx-elf-objcopy" -O binary "$elf" "$tmp/rom.bin"
size=$(stat -c %s "$tmp/rom.bin")
if [ "$size" != 524288 ]; then
  echo "ROM image is $size bytes, expected 524288" >&2
  exit 1
fi

declare -A A=()
for s in checks failures first_failure finished; do
  A[$s]=$("$G/rx-elf-nm" "$elf" | awk -v s="_$s" '$3 == s {print $1}')
done
{
  sleep "${RUN_SECONDS:-3}"
  for s in "${!A[@]}"; do echo "xp /1wd 0x${A[$s]}"; done
  echo "info registers"
  echo quit
} | timeout 60 "$QEMU" -M gdbsim-r5f562n8 ${QEMU_CPU:+-cpu "$QEMU_CPU"} ${QEMU_FLAGS:-} \
    -bios "$qtmp/rom.bin" \
    -display none -serial file:"$qtmp/sci0.txt" -monitor stdio 2>&1 \
  | tr -d '\r' > "$tmp/monitor.log" || true

echo "--- SCI0"
tr -d '\r' < "$tmp/sci0.txt"
echo "---"
# The monitor prints addresses as 16 (QEMU 8) or 8 (QEMU 11) hex digits.
get() {
  local key
  key=$(printf '%x' $((16#${A[$1]})))
  awk -v k="$key" '{a = tolower($1); sub(/:$/, "", a); sub(/^0+/, "", a)
                    if (a == k) print $2}' "$tmp/monitor.log"
}
label=$(basename "$crate")-$profile${RX_CPU:+-$RX_CPU}${RUST_EXTRA_FLAGS:+ ($RUST_EXTRA_FLAGS)}
if [ "$(get finished)" != "1" ]; then
  pc=$(grep -o 'pc=0x[0-9a-f]*' "$tmp/monitor.log" | head -1)
  echo "[$label] did not finish ($pc)"
  exit 1
fi
echo "[$label] checks=$(get checks) failures=$(get failures) first=$(get first_failure)"
[ "$(get failures)" = "0" ]
