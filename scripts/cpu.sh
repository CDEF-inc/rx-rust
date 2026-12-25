# Sourced by the test scripts: the settings for RX_CPU, a QEMU CPU model of
# CDEF-inc/qemu (rx62n, rxv2, rxv3, rxv3e).
#
#   MCPU             llc's and GNU as's -mcpu
#   QEMU_CPU         qemu-system-rx -cpu (unless already set)
#   RUST_TARGET      the Rust target for the core (always set; RX_TARGET
#                    overrides it)
#   RUST_CPU_FLAGS   rustc flags on top of RUST_TARGET's defaults
#   FLOAT_ALT_FLAGS  rustc flags for the other float mode: the f targets
#                    flush denormals by default, rxv1-none-elf does not
#
# rx62n is RXv1 with the single-precision FPU (the GCC-compiled test drivers
# use the FPU, so the RXv1 runs use it). Without RX_CPU the scripts keep
# their defaults (rxv1-none-elf, QEMU's default core rx62n).
RUST_TARGET=rxv1-none-elf
FLOAT_ALT_FLAGS="-C target-feature=+fpu,+flush-denormals"
if [ -n "${RX_CPU:-}" ]; then
  case $RX_CPU in
    rx62n)
      MCPU=rxv1
      RUST_CPU_FLAGS="-C target-feature=+fpu" ;;
    rxv2)
      MCPU=rxv2 RUST_TARGET=rxv2f-none-elf RUST_CPU_FLAGS= ;;
    rxv3)
      MCPU=rxv3 RUST_TARGET=rxv3fd-none-elf RUST_CPU_FLAGS= ;;
    rxv3e)
      MCPU=rxv3e RUST_TARGET=rxv3fd-none-elf RUST_CPU_FLAGS="-C target-cpu=rxv3e" ;;
    *)
      echo "unknown RX_CPU $RX_CPU (rx62n, rxv2, rxv3, rxv3e)" >&2
      exit 2 ;;
  esac
  [ "$RUST_TARGET" = rxv1-none-elf ] || FLOAT_ALT_FLAGS="-C target-feature=-flush-denormals"
  : "${QEMU_CPU:=$RX_CPU}"
  export MCPU QEMU_CPU RUST_CPU_FLAGS
fi
RUST_TARGET=${RX_TARGET:-$RUST_TARGET}
export RUST_TARGET FLOAT_ALT_FLAGS
