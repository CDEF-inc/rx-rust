#!/bin/bash
# Checks that an RX ELF has no DFPU instruction (rxv3f-none-elf is for RXv3
# cores without the DFPU, such as the RX66T): no dmov, dadd, dsub, dmul,
# ddiv, dsqrt, dcmp*, dround, dtof, ftod, dtoi, dtou, itod, utod, mvtdc,
# mvfdc, mvfdr, dpushm, dpopm.
#
#   check-no-dfpu.sh ELF
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
elf=$1
insns=$("$root/build/llvm/bin/llvm-objdump" -d --no-show-raw-insn "$elf" |
  awk -F'\t' 'NF >= 2 { split($2, a, " "); print a[1] }' |
  grep -E '^(dmov|dadd|dsub|dmul|ddiv|dsqrt|dcmp|dround|dtof|ftod|dtoi|dtou|itod|utod|mvtdc|mvfdc|mvfdr|dpushm|dpopm)' | sort | uniq -c || true)
if [ -n "$insns" ]; then
  echo "DFPU instructions in $elf:" >&2
  echo "$insns" >&2
  exit 1
fi
echo "no DFPU instruction in $elf"
