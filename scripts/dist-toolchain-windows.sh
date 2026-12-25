#!/bin/bash
# dist-toolchain.sh for Windows: packs what scripts/build-windows.sh built
# into one zip. Runs in Git Bash.
#
#   dist-toolchain-windows.sh [NAME]   -> build/dist/NAME.zip
#                                         (default rx-toolchain-x86_64-windows)
#
# The zip holds NAME/ with
#   bin/       rustc, cargo, ld.lld, llvm-{objcopy,objdump,nm,size,readelf,
#              readobj,ar,strip,strings,addr2line,symbolizer} and the same as
#              rx-elf-* (copies: a zip has no links), qemu-system-rx and the
#              MinGW DLLs it needs, lldb, rustc_driver and liblldb
#   lib/       rustlib/x86_64-pc-windows-msvc (the host std, for build scripts
#              and proc macros; bin/rust-lld), rustlib/rxv1-none-elf,
#              rxv2f-none-elf, rxv3f-none-elf, rxv3fd-none-elf (core, alloc
#              and compiler_builtins, built for each target) and the
#              deprecated rx-none-elf (built for rxv1),
#              rustlib/src/rust/library (core
#              etc. for -Zbuild-std)
#   VERSIONS   the commits it was built from
#   COPYRIGHT, LICENSE-APACHE, LICENSE-MIT  the Rust project's (rustc,
#              cargo, core and the other libraries)
#   LICENSE.TXT  llvm-project's (Apache-2.0 WITH LLVM-exception: lld, the
#              LLVM tools, LLDB)
#   COPYING.QEMU  QEMU's (GPL-2.0), from CDEF-inc/qemu at the commit in
#              VERSIONS
#   THIRD_PARTY_LICENSES  every component (the SBOM's packages) with its
#              copyright notices and license texts (scripts/licenses.py)
#   SBOM.spdx.json, SBOM.cdx.json  the software bill of materials, as SPDX
#              2.3 and as CycloneDX 1.6 (scripts/sbom.py), also written next
#              to the zip as build/dist/NAME.spdx.json and NAME.cdx.json
#
# To use it: put NAME\bin on PATH and set RUSTC=NAME\bin\rustc.exe
# (RUSTC_BOOTSTRAP=1 only for -Zbuild-std). Linking build scripts needs the MSVC linker (Visual
# Studio Build Tools), as with any x86_64-pc-windows-msvc Rust; in Git Bash
# its directory has to come before /usr/bin, whose link is not the linker.
# The rest needs nothing installed: the MSVC runtime is linked statically.
# scripts/check-dist.sh tests a zip (in Git Bash).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
host=x86_64-pc-windows-msvc
s1=$root/rust/build/$host/stage1
L=$root/build/llvm/bin
Q=$root/build/qemu-windows
name=${1:-rx-toolchain-x86_64-windows}
[ -f "$s1/bin/rustc.exe" ] || { echo "no stage1 rustc; run scripts/build-windows.sh rustc" >&2; exit 2; }
[ -f "$s1/lib/rustlib/$host/bin/rust-lld.exe" ] || { echo "no rust-lld in the sysroot; run scripts/build-windows.sh rustc" >&2; exit 2; }
for t in lld llvm-objcopy llvm-objdump llvm-nm llvm-size llvm-readobj llvm-ar llvm-strings llvm-symbolizer; do
  [ -f "$L/$t.exe" ] || { echo "no $L/$t.exe; run scripts/build-windows.sh llvm" >&2; exit 2; }
done
[ -f "$Q/qemu-system-rx.exe" ] || { echo "no $Q/qemu-system-rx.exe; run scripts/build-windows.sh qemu" >&2; exit 2; }

tmp=$root/build/dist/tmp
rm -rf "$tmp"
trap 'rm -rf "$tmp"' EXIT
d=$tmp/$name
mkdir -p "$d/bin" "$d/lib/rustlib/src/rust"
cp "$s1/bin/rustc.exe" "$s1"/bin/rustc_driver-*.dll "$root/rust/build/$host/stage0/bin/cargo.exe" "$d/bin/"
cp -r "$s1/lib/rustlib/$host" "$d/lib/rustlib/"
# The RX targets' prebuilt core, alloc and compiler_builtins, so that
# programs build on this stable rustc without -Zbuild-std (rx-none-elf, RXv1
# code, is deprecated and goes at the 1.102 port).
for t in rxv1-none-elf rxv2f-none-elf rxv3f-none-elf rxv3fd-none-elf rx-none-elf; do
  [ -d "$s1/lib/rustlib/$t/lib" ] || { echo "no $t libraries in the sysroot; run the rustc build again" >&2; exit 2; }
  cp -r "$s1/lib/rustlib/$t" "$d/lib/rustlib/"
done
tar -C "$root/rust" -cf - --exclude=.git library | tar -C "$d/lib/rustlib/src/rust" -xf -
cp "$Q"/* "$d/bin/"
# The MSYS2 packages of QEMU's DLLs, which the CI's qemu build records
# (windows.yml); without them the SBOM names only the files.
: > "$tmp/libs.txt"
for dll in "$Q"/*.dll; do
  f=$(basename "$dll")
  line=$(grep -F "$f	" "$root/build/qemu-windows.packages" 2> /dev/null | head -1 || true)
  [ -n "$line" ] && echo "$line" >> "$tmp/libs.txt" || printf '%s\t\t\n' "$f" >> "$tmp/libs.txt"
done
cp "$s1/lib/rustlib/$host/bin/rust-lld.exe" "$d/bin/ld.lld.exe"
for t in objcopy objdump nm size readobj ar strings symbolizer; do
  cp "$L/llvm-$t.exe" "$d/bin/"
done
cp "$d/bin/llvm-objcopy.exe" "$d/bin/llvm-strip.exe"
cp "$d/bin/llvm-readobj.exe" "$d/bin/llvm-readelf.exe"
cp "$d/bin/llvm-symbolizer.exe" "$d/bin/llvm-addr2line.exe"
for t in objcopy objdump nm size readelf ar strip strings addr2line; do
  cp "$d/bin/llvm-$t.exe" "$d/bin/rx-elf-$t.exe"
done
lldb=$root/build/lldb/bin
lldb_xml=
if [ -f "$lldb/lldb.exe" ]; then
  cp "$lldb/lldb.exe" "$lldb/liblldb.dll" "$d/bin/"
  # liblldb links libxml2 statically (build-windows.sh lldb), for the SBOM.
  lldb_xml=$(grep -o 'xml_version=[0-9.]*' "$root/scripts/build-windows.sh" | head -1 | cut -d= -f2)
else
  echo "no build/lldb/bin/lldb.exe (build-windows.sh lldb): the zip has no LLDB" >&2
fi

{
  echo "rx-rust        $(git -C "$root" rev-parse HEAD)"
  echo "rust           $(git -C "$root/rust" rev-parse HEAD)"
  echo "llvm-project   $(git -C "$root/rust/src/llvm-project" rev-parse HEAD)"
  echo "qemu           $(grep -v '^#' "$root/scripts/qemu.commit") (scripts/qemu.commit)"
  echo "rustc          $("$d/bin/rustc" -V)"
  echo "llvm tools     $("$d/bin/llvm-objcopy" --version | grep -i 'llvm version' | head -1 | sed 's/^ *//')"
  echo "qemu-system-rx $("$d/bin/qemu-system-rx" --version | head -1 | tr -d '\r')"
  [ -f "$d/bin/lldb.exe" ] && echo "lldb           $("$d/bin/lldb" --version | head -1)"
} > "$d/VERSIONS"
cat "$d/VERSIONS"

qemu_commit=$(grep -v '^#' "$root/scripts/qemu.commit")
# The licenses go with the programs: the Rust project's, llvm-project's,
# and QEMU's (GPL-2.0) from the commit it was built from (the checkout's,
# else fetched at that commit: the CI has no checkout).
for f in COPYRIGHT LICENSE-APACHE LICENSE-MIT; do
  cp "$root/rust/$f" "$d/$f"
done
cp "$root/rust/src/llvm-project/llvm/LICENSE.TXT" "$d/LICENSE.TXT"
qemu_dir="$root/../qemu"
if [ -f "$qemu_dir/COPYING" ] && [ "$(git -C "$qemu_dir" rev-parse HEAD 2>/dev/null)" = "$qemu_commit" ]; then
  cp "$qemu_dir/COPYING" "$d/COPYING.QEMU"
else
  curl -fsSL --retry 3 -o "$d/COPYING.QEMU" \
    "https://raw.githubusercontent.com/CDEF-inc/qemu/$qemu_commit/COPYING" ||
    { echo "cannot fetch QEMU's COPYING at $qemu_commit" >&2; exit 2; }
fi

# Windows's python (python3 may be missing, or the Store's stub that fails);
# the paths go to it in Windows form.
py=python3
python3 -c '' 2> /dev/null || py=python
"$py" "$(cygpath -m "$root/scripts/sbom.py")" --out "$(cygpath -m "$d/SBOM.spdx.json")" \
  --cyclonedx "$(cygpath -m "$d/SBOM.cdx.json")" \
  --name "$name" --root "$(cygpath -m "$root")" \
  --rx-rust "$(git -C "$root" rev-parse HEAD)" --rust "$(git -C "$root/rust" rev-parse HEAD)" \
  --llvm "$(git -C "$root/rust/src/llvm-project" rev-parse HEAD)" \
  --qemu "$(grep -v '^#' "$root/scripts/qemu.commit")" \
  --qemu-version "$("$d/bin/qemu-system-rx" --version | head -1 | tr -d '\r')" \
  --rustc-version "$("$d/bin/rustc" -V)" --cargo-version "$("$d/bin/cargo" -V)" \
  ${lldb_xml:+--libxml2 "$lldb_xml"} --libs "$(cygpath -m "$tmp/libs.txt")" --libs-kind msys2
# The list of the components with their copyright notices and license
# texts; it also puts the crates' licenses into the SBOMs. The MSYS2
# packages' license files are those the CI's qemu build copied
# (windows.yml).
"$py" "$(cygpath -m "$root/scripts/licenses.py")" --sbom "$(cygpath -m "$d/SBOM.spdx.json")" \
  --cyclonedx "$(cygpath -m "$d/SBOM.cdx.json")" --out "$(cygpath -m "$d/THIRD_PARTY_LICENSES")" \
  --root "$(cygpath -m "$root")" --msys2-licenses "$(cygpath -m "$root/build/qemu-windows-licenses")" \
  --cache "$(cygpath -m "$root/build/dist/license-cache")"

out=$root/build/dist/$name.zip
rm -f "$out"
# Windows's own tar (bsdtar); Git Bash's cannot write a zip.
(cd "$tmp" && "$SYSTEMROOT/System32/tar.exe" -a -cf "$(cygpath -w "$out")" "$name")
cp "$d/SBOM.spdx.json" "$root/build/dist/$name.spdx.json"
cp "$d/SBOM.cdx.json" "$root/build/dist/$name.cdx.json"
ls -l "$out" "$root/build/dist/$name".{spdx,cdx}.json
