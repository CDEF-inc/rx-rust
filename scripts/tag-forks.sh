#!/bin/bash
# Tags the fork commits a toolchain release is built from, so that each one
# stays reachable and the release can link its sources by tag (OpenChain
# policy §6.2, #219): rust, llvm-project and qemu from the release's
# VERSIONS, and object (the `Architecture::Rx` fork that rustc patches in)
# from that rust commit's Cargo.lock.
#
#   tag-forks.sh [-n] RELEASE    e.g. tag-forks.sh toolchain-2026-11-18
#
# Each fork CDEF-inc/REPO gets the annotated tag rx-rust/RELEASE on its
# commit. A tag that is already there must point at the same commit: the
# script never moves one. -n only checks and prints. Then it prints the
# "Sources" table for the release notes, with the links by tag.
#
# Needs gh, logged in with write access to the forks. Run it when the
# release is published (README, "Releases").
set -eu
dry=
[ "${1:-}" = -n ] && { dry=1; shift; }
[ $# -eq 1 ] || { echo "usage: $0 [-n] RELEASE" >&2; exit 2; }
rel=$1
org=CDEF-inc
name=rx-rust/$rel

versions=$(gh release download "$rel" -R "$org/rx-rust" -p VERSIONS -O -) ||
  { echo "cannot get VERSIONS of the release $rel" >&2; exit 2; }
commit() { awk -v k="$1" '$1 == k {print $2}' <<< "$versions"; }
rx_rust=$(commit rx-rust)
rust=$(commit rust)
llvm=$(commit llvm-project)
qemu=$(commit qemu)
[ -n "$rust" ] && [ -n "$llvm" ] || { echo "VERSIONS has no rust or llvm-project commit" >&2; exit 2; }
# object: pinned by rev in the rust fork's Cargo.toml, so Cargo.lock has
# "git+https://github.com/CDEF-inc/object?rev=REV#REV" (none before rust#37).
# A failed fetch must not pass for a lock without the fork: get the lock
# first, and stop before tagging anything if that fails.
lock=$(gh api -H 'Accept: application/vnd.github.raw' "repos/$org/rust/contents/Cargo.lock?ref=$rust") &&
  grep -q '^\[\[package\]\]' <<< "$lock" ||
  { echo "cannot get Cargo.lock of rust $rust" >&2; exit 2; }
object=$(sed -n "s|^source = \"git+https://github.com/$org/object?rev=[0-9a-f]*#\([0-9a-f]*\)\"|\1|p" <<< "$lock" | sort -u)
[ "$(wc -l <<< "$object")" -le 1 ] || { echo "Cargo.lock has more than one object commit" >&2; exit 2; }

# tag REPO COMMIT: create rx-rust/RELEASE on COMMIT in CDEF-inc/REPO, or check
# the one that is there.
status=0
tag() {
  local repo=$1 sha=$2 ref obj type
  gh api "repos/$org/$repo/commits/$sha" --jq .sha > /dev/null 2>&1 ||
    { echo "FAIL  $repo: no commit $sha" >&2; status=1; return; }
  if ref=$(gh api "repos/$org/$repo/git/ref/tags/$name" --jq '.object.type + " " + .object.sha' 2>/dev/null); then
    read -r type obj <<< "$ref"
    [ "$type" = tag ] && obj=$(gh api "repos/$org/$repo/git/tags/$obj" --jq .object.sha)
    if [ "$obj" = "$sha" ]; then
      echo "ok    $repo: $name is already on $sha" >&2
    else
      echo "FAIL  $repo: $name is on $obj, not $sha (not moved)" >&2; status=1
    fi
    return
  fi
  if [ -n "$dry" ]; then
    echo "would tag $repo $sha as $name" >&2
    return
  fi
  obj=$(gh api "repos/$org/$repo/git/tags" -f tag="$name" -f object="$sha" -f type=commit \
    -f message="The $repo commit of the RX toolchain release $rel (https://github.com/$org/rx-rust/releases/tag/$rel)" \
    --jq .sha)
  gh api "repos/$org/$repo/git/refs" -f ref="refs/tags/$name" -f sha="$obj" > /dev/null
  echo "tag   $repo: $name on $sha" >&2
}

tag rust "$rust"
tag llvm-project "$llvm"
[ -n "$qemu" ] && tag qemu "$qemu"
[ -n "$object" ] && tag object "$object"
[ $status -eq 0 ] || exit $status

# The table for the release notes.
link() { echo "https://github.com/$org/$1/tree/$2"; }
echo "| Component | Source |"
echo "|---|---|"
[ -n "$rx_rust" ] && echo "| rx-rust | $(link rx-rust "$rel") (commit \`$rx_rust\`) |"
echo "| rust | $(link rust "$name") (commit \`$rust\`) |"
echo "| llvm-project | $(link llvm-project "$name") (commit \`$llvm\`; rustc's LLVM, lld, the LLVM tools and LLDB) |"
[ -n "$object" ] && echo "| object | $(link object "$name") (commit \`$object\`; a rustc dependency) |"
[ -n "$qemu" ] && echo "| qemu | $(link qemu "$name") (commit \`$qemu\`) |"
exit 0
