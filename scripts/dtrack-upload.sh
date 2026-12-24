#!/bin/bash
# Registers a toolchain release's CycloneDX SBOMs in Dependency-Track
# (OpenChain policy §6.1, #221): one project per archive,
# rx-toolchain-x86_64-linux and rx-toolchain-x86_64-windows, with the
# release as its version. Older versions stay, and the new one is marked as
# the latest.
#
#   dtrack-upload.sh [-n] RELEASE [SBOM.cdx.json ...]
#
# Without files, it takes the release's rx-toolchain-*.cdx.json (gh release
# download). For each SBOM, it uploads it (POST /api/v1/bom with
# autoCreate), waits until Dependency-Track has processed it, and checks that
# the project has as many components as the SBOM. -n only checks the files
# and prints what it would do.
#
# Environment:
#   DTRACK_URL      the server (default https://sbom-tracer.cdef-inc.com)
#   DEPENDENCYTRACK_APIKEY  an API key with BOM_UPLOAD, PROJECT_CREATION_UPLOAD and
#                   VIEW_PORTFOLIO; it is passed to curl in a header file,
#                   not on the command line, and never printed
#
# Needs curl, python3 and, without files, gh. Run it when the release is
# published (README, "Releases").
set -eu
dry=
[ "${1:-}" = -n ] && { dry=1; shift; }
[ $# -ge 1 ] || { echo "usage: $0 [-n] RELEASE [SBOM.cdx.json ...]" >&2; exit 2; }
rel=$1; shift
url=${DTRACK_URL:-https://sbom-tracer.cdef-inc.com}
url=${url%/}
url=${url%/api/v1/bom}
py=python3
python3 -c '' 2> /dev/null || py=python

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [ $# -eq 0 ]; then
  gh release download "$rel" -R CDEF-inc/rx-rust -p 'rx-toolchain-*.cdx.json' -D "$tmp" ||
    { echo "cannot get the SBOMs of the release $rel" >&2; exit 2; }
  set -- "$tmp"/rx-toolchain-*.cdx.json
fi
if [ -z "$dry" ]; then
  [ -n "${DEPENDENCYTRACK_APIKEY:-}" ] || { echo "set DEPENDENCYTRACK_APIKEY" >&2; exit 2; }
  printf 'X-Api-Key: %s\n' "$DEPENDENCYTRACK_APIKEY" > "$tmp/key"
  chmod 600 "$tmp/key"
fi

# json FILE EXPR: EXPR on the JSON document d in FILE.
json() { "$py" -c "import json,sys; d=json.load(open(sys.argv[1], encoding='utf-8')); print($2)" "$1"; }

status=0
for f in "$@"; do
  [ "$(json "$f" 'd.get("bomFormat")')" = CycloneDX ] || { echo "FAIL  $f: not a CycloneDX BOM" >&2; status=1; continue; }
  name=$(json "$f" 'd["metadata"]["component"]["name"]')
  n=$(json "$f" 'len(d["components"])')
  if [ -n "$dry" ]; then
    echo "would upload $(basename "$f") as $name $rel ($n components) to $url"
    continue
  fi
  curl -sS -o "$tmp/up.json" -w '%{http_code}' -H @"$tmp/key" -X POST "$url/api/v1/bom" \
    -F autoCreate=true -F "projectName=$name" -F "projectVersion=$rel" -F isLatest=true \
    -F "bom=@$f" > "$tmp/code" || true
  code=$(cat "$tmp/code")
  if [ "$code" != 200 ]; then
    echo "FAIL  $name $rel: HTTP $code: $(head -c 2000 "$tmp/up.json")" >&2; status=1; continue
  fi
  token=$(json "$tmp/up.json" 'd["token"]')
  # Processing is asynchronous: wait for it (up to 10 minutes).
  for i in $(seq 120); do
    curl -sS -f -H @"$tmp/key" "$url/api/v1/event/token/$token" -o "$tmp/ev.json" || true
    [ -s "$tmp/ev.json" ] && [ "$(json "$tmp/ev.json" 'd.get("processing")')" = False ] && break
    sleep 5
  done
  curl -sS -f -G -H @"$tmp/key" "$url/api/v1/project/lookup" \
    --data-urlencode "name=$name" --data-urlencode "version=$rel" -o "$tmp/p.json" ||
    { echo "FAIL  $name $rel: no project after the upload" >&2; status=1; continue; }
  uuid=$(json "$tmp/p.json" 'd["uuid"]')
  have=$(curl -sS -f -D - -o /dev/null -H @"$tmp/key" "$url/api/v1/component/project/$uuid?pageSize=1" |
    tr -d '\r' | sed -n 's/^[Xx]-[Tt]otal-[Cc]ount: *//p')
  if [ "${have:-0}" -eq "$n" ]; then
    echo "ok    $name $rel: $have components ($url/projects/$uuid)"
  else
    echo "FAIL  $name $rel: ${have:-no} components in Dependency-Track, $n in the SBOM ($url/projects/$uuid)" >&2
    status=1
  fi
done
exit $status
