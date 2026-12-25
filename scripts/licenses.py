#!/usr/bin/env python3
"""Writes THIRD_PARTY_LICENSES for a dist-toolchain archive: the list of its
components and the copyright notice and license text of each (OpenChain
policy §7, #220). The components are the packages of the archive's SPDX
SBOM (scripts/sbom.py), so the list and the SBOM agree.

  licenses.py --sbom SBOM.spdx.json [--cyclonedx SBOM.cdx.json]
              --out THIRD_PARTY_LICENSES --root ROOT
              [--msys2-licenses DIR] [--cache DIR]

Where each component's texts come from:
- rx-rust, rust, llvm-project, qemu: the files at the archive's top level
  (COPYRIGHT, LICENSE-APACHE, LICENSE-MIT, LICENSE.TXT, COPYING.QEMU), which
  the list names;
- cargo: LICENSE-MIT, LICENSE-APACHE and LICENSE-THIRD-PARTY of rust-lang/cargo
  at the commit in its version;
- libxml2: its Copyright file, from the release tarball (checked against
  the SHA-256 in scripts/build-lldb.sh or build-windows.sh);
- Debian / Ubuntu packages: /usr/share/doc/PKG/copyright, and the
  /usr/share/common-licenses texts it refers to;
- MSYS2 packages: DIR/PKG/ (the package's share/licenses/NAME, which the
  Windows workflow copies there);
- crates: the license files at the top of the .crate (checked against
  Cargo.lock's SHA-256) or of the git commit. A crate with none gets the
  SPDX standard texts of its licenses (spdx/license-list-data).

It also writes each crate's license (Cargo.toml's `license`) into the SBOMs,
which had NOASSERTION. It fails if a component has no text.
"""
import argparse
import hashlib
import io
import json
import lzma
import os
import re
import sys
import tarfile
import time
import urllib.error
import urllib.request

sys.dont_write_bytecode = True  # no scripts/__pycache__
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sbom  # noqa: E402  (cyclonedx(), for the CycloneDX SBOM)

LICENSE_FILE = re.compile(
    r"^(LICEN[CS]E|COPYING|COPYRIGHT|NOTICE|UNLICENSE)([-._].*)?$", re.I)
# The standard license texts, for a crate that has no license file.
SPDX_TEXTS = "https://raw.githubusercontent.com/spdx/license-list-data/v3.25.0/text"
# The archive's own files, which the list names instead of repeating.
TOP_FILES = {
    "rx-rust": ["LICENSE-APACHE", "LICENSE-MIT"],
    "rust": ["COPYRIGHT", "LICENSE-APACHE", "LICENSE-MIT"],
    "llvm-project": ["LICENSE.TXT"],
    "qemu": ["COPYING.QEMU"],
}


def fetch(url, cache, sha256=None):
    """The bytes at url, from the cache if there; checked against sha256."""
    path = None
    if cache:
        path = os.path.join(cache, hashlib.sha256(url.encode()).hexdigest()[:24])
        if os.path.exists(path):
            with open(path, "rb") as f:
                data = f.read()
            if not sha256 or hashlib.sha256(data).hexdigest() == sha256:
                return data
    req = urllib.request.Request(url, headers={"User-Agent": "rx-rust-licenses"})
    # A busy server (crates.io's CDN answers 503 "Backend.max_conn reached")
    # often recovers in seconds: wait longer each time. A 4xx will not.
    for attempt in range(6):
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                data = r.read()
            break
        except OSError as e:
            client = isinstance(e, urllib.error.HTTPError) and e.code < 500
            if client or attempt == 5:
                raise SystemExit(f"{url}: {e}")
            time.sleep(5 << attempt)
    if sha256 and hashlib.sha256(data).hexdigest() != sha256:
        raise SystemExit(f"{url}: SHA-256 is not {sha256}")
    if path:
        os.makedirs(cache, exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)
    return data


def read_text(data):
    return data.decode("utf-8", errors="replace").replace("\r\n", "\n")


def top_files(tar):
    """The license files at the top directory of a source tarball, and its
    Cargo.toml if any: {name: text}."""
    out = {}
    for m in tar.getmembers():
        parts = m.name.split("/")
        if len(parts) != 2 or not m.isfile():
            continue
        if LICENSE_FILE.match(parts[1]) or parts[1] == "Cargo.toml":
            out[parts[1]] = read_text(tar.extractfile(m).read())
    return out


def cargo_license(toml):
    """Cargo.toml's license expression (old "A/B" as "A OR B"), and its
    license-file."""
    pkg = re.split(r"^\[(?!package\])", toml, flags=re.M)[0]
    lic = re.search(r'^license\s*=\s*"([^"]*)"', pkg, re.M)
    lf = re.search(r'^license-file\s*=\s*"([^"]*)"', pkg, re.M)
    expr = lic.group(1).strip() if lic else None
    if expr and "/" in expr and " OR " not in expr:
        expr = " OR ".join(p.strip() for p in expr.split("/"))
    return expr, lf.group(1) if lf else None


def crate_texts(p, cache):
    dl = p["downloadLocation"]
    ck = next((c["checksumValue"] for c in p.get("checksums", [])), None)
    if dl.startswith("https://crates.io/api/v1/crates/"):
        n, v = p["name"], p["versionInfo"]
        data = fetch(f"https://static.crates.io/crates/{n}/{n}-{v}.crate", cache, ck)
    elif dl.startswith("git+https://github.com/"):
        url, _, rev = dl[4:].rpartition("@")
        repo = url[len("https://github.com/"):].removesuffix(".git")
        data = fetch(f"https://codeload.github.com/{repo}/tar.gz/{rev}", cache)
    else:
        raise SystemExit(f"{p['name']}: no source to take the license from ({dl})")
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        files = top_files(tar)
        expr, lf = cargo_license(files.pop("Cargo.toml", ""))
        if lf and os.path.basename(lf) not in files:
            # license-file in a subdirectory
            for m in tar.getmembers():
                if m.isfile() and m.name.split("/", 1)[-1] == lf.lstrip("./"):
                    files[lf] = read_text(tar.extractfile(m).read())
    if not files:
        ids = [i for i in re.findall(r"[A-Za-z0-9.+-]+", expr or "")
               if i not in ("OR", "AND", "WITH")]
        files = {f"(the SPDX standard text of {i}; the crate has no license file)":
                 read_text(fetch(f"{SPDX_TEXTS}/{i}.txt", cache)) for i in ids}
    return expr, files


def deb_texts(pkg):
    path = f"/usr/share/doc/{pkg}/copyright"
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    out = {path: text}
    for ref in sorted(set(re.findall(r"/usr/share/common-licenses/[A-Za-z0-9.+_-]*[A-Za-z0-9]", text))):
        if os.path.isfile(ref):
            with open(ref, encoding="utf-8", errors="replace") as f:
                out[ref] = f.read()
    return out


def dir_texts(d):
    out = {}
    if os.path.isdir(d):
        for dp, _, fs in sorted(os.walk(d)):
            for f in sorted(fs):
                with open(os.path.join(dp, f), "rb") as fh:
                    out[os.path.relpath(os.path.join(dp, f), os.path.dirname(d)).replace(os.sep, "/")] = read_text(fh.read())
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--sbom", required=True)
    ap.add_argument("--cyclonedx")
    ap.add_argument("--out", required=True)
    ap.add_argument("--root", required=True)
    ap.add_argument("--msys2-licenses")
    ap.add_argument("--cache")
    a = ap.parse_args()

    with open(a.sbom, encoding="utf-8") as f:
        doc = json.load(f)
    top = doc["documentDescribes"][0]

    entries, missing = [], []
    for p in doc["packages"]:
        sid, name, ver = p["SPDXID"], p["name"], p["versionInfo"]
        if sid == top:
            continue
        refs, texts = [], {}
        if name in TOP_FILES and not sid.startswith("SPDXRef-Package-crate-"):
            refs = TOP_FILES[name]
        elif sid == "SPDXRef-Package-cargo":
            m = re.search(r"\(cargo \S+ \(([0-9a-f]+) ", p.get("comment", ""))
            if m:
                for f in ("LICENSE-MIT", "LICENSE-APACHE", "LICENSE-THIRD-PARTY"):
                    texts[f] = read_text(fetch(
                        f"https://raw.githubusercontent.com/rust-lang/cargo/{m.group(1)}/{f}", a.cache))
        elif sid == "SPDXRef-Package-libxml2":
            # The SHA-256 next to this version in the LLDB build scripts.
            sha = None
            for s in ("build-lldb.sh", "build-windows.sh"):
                with open(os.path.join(a.root, "scripts", s), encoding="utf-8") as f:
                    t = f.read()
                m = re.search(r"\bxml_sha256=([0-9a-f]{64})", t)
                if m and f"xml_version={ver}" in t:
                    sha = m.group(1)
                    break
            if not sha:
                raise SystemExit(f"libxml2 {ver}: no SHA-256 in the LLDB build scripts")
            data = fetch(p["downloadLocation"], a.cache, sha)
            with tarfile.open(fileobj=io.BytesIO(lzma.decompress(data))) as tar:
                texts = top_files(tar)
            texts.pop("Cargo.toml", None)
        elif sid.startswith("SPDXRef-Package-deb-"):
            texts = deb_texts(name)
        elif sid.startswith("SPDXRef-Package-msys2-"):
            short = re.sub(r"^mingw-w64-(ucrt-|clang-)?x86_64-", "", name)
            texts = dir_texts(os.path.join(a.msys2_licenses or "", short))
        elif sid.startswith("SPDXRef-Package-crate-"):
            expr, texts = crate_texts(p, a.cache)
            if expr and p["licenseDeclared"] == "NOASSERTION":
                p["licenseDeclared"] = expr
        if not refs and not texts:
            missing.append(f"{name} {ver}")
        entries.append((p, refs, texts))
    if missing:
        raise SystemExit("no license text for: " + ", ".join(missing))

    # Identical texts (the Apache-2.0 of many crates) are written once.
    seen = {}
    out = io.StringIO()
    w = out.write
    w(f"Third-party components of {doc['name']}\n\n")
    w("Each component of this archive keeps its own license. This file lists\n"
      "them (the same packages as SBOM.spdx.json and SBOM.cdx.json) and then\n"
      "gives, for each, its copyright notices and license texts. Where a\n"
      "text is the same as one given before, it says so instead of\n"
      "repeating it.\n\n")
    w("Component | Version | License | Source\n")
    for p, _, _ in entries:
        w(f"- {p['name']} | {p['versionInfo']} | {p['licenseDeclared']} | {p['downloadLocation']}\n")
    for p, refs, texts in entries:
        w("\n" + "=" * 78 + "\n")
        w(f"== Component: {p['name']} {p['versionInfo']}\n")
        w(f"License: {p['licenseDeclared']}\nSource: {p['downloadLocation']}\n")
        if p.get("comment"):
            w(f"{p['comment']}\n")
        for r in refs:
            w(f"\n{r}: in this archive (top level).\n")
        for fname, text in texts.items():
            h = hashlib.sha256(text.strip().encode()).hexdigest()
            if h in seen:
                w(f"\n{fname}: the same text as {seen[h]}.\n")
                continue
            seen[h] = f"{fname} of {p['name']} {p['versionInfo']}"
            w(f"\n--- {fname} ---\n{text.rstrip()}\n")
    with open(a.out, "w", encoding="utf-8", newline="\n") as f:
        f.write(out.getvalue())
    print(f"{a.out}: {len(entries)} components, {len(seen)} texts")

    with open(a.sbom, "w", encoding="utf-8", newline="\n") as f:
        json.dump(doc, f, indent=1)
        f.write("\n")
    if a.cyclonedx:
        with open(a.cyclonedx, encoding="utf-8") as f:
            old = json.load(f)
        bom = sbom.cyclonedx(doc)
        # Keep the serial number and timestamp of the BOM sbom.py wrote.
        bom["serialNumber"] = old["serialNumber"]
        with open(a.cyclonedx, "w", encoding="utf-8", newline="\n") as f:
            json.dump(bom, f, indent=1)
            f.write("\n")


if __name__ == "__main__":
    main()
