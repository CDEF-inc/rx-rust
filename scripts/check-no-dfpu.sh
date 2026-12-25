#!/bin/bash
# Checks that an RX ELF has no DFPU instruction (rxv3f-none-elf is for RXv3
# cores without the DFPU, such as the RX66T): no dmov, dadd, dsub, dmul,
# ddiv, dsqrt, dcmp*, dround, dtof, ftod, dtoi, dtou, itod, utod, mvtdc,
# mvfdc, mvfdr, dpushm, dpopm.
#
#   check-no-dfpu.sh ELF
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
elf=$1
# Disassemble first, so that a missing ELF or a failing llvm-objdump fails
# the check instead of looking like "no match".
dis=$("$root/build/llvm/bin/llvm-objdump" -d --no-show-raw-insn "$elf")
[ -n "$dis" ] || { echo "llvm-objdump printed nothing for $elf" >&2; exit 1; }
mnemonics=$(printf '%s\n' "$dis" | awk -F'\t' 'NF >= 2 { split($2, a, " "); print a[1] }')
[ -n "$mnemonics" ] || { echo "no instructions found in $elf" >&2; exit 1; }
# grep exits 1 when nothing matches, which is the passing case.
insns=$(printf '%s\n' "$mnemonics" |
  { grep -E '^(dmov|dadd|dsub|dmul|ddiv|dsqrt|dcmp|dround|dtof|ftod|dtoi|dtou|itod|utod|mvtdc|mvfdc|mvfdr|dpushm|dpopm)' || [ $? = 1 ]; } |
  sort | uniq -c)
if [ -n "$insns" ]; then
  echo "DFPU instructions in $elf:" >&2
  echo "$insns" >&2
  exit 1
fi
echo "no DFPU instruction in $elf"
