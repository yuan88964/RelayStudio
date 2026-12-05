#!/usr/bin/env python3
"""Build the pinned Relay Studio core without modifying the upstream checkout.

Requires Python 3, git, and Go 1.26.5. Use a dedicated work directory. Native
source changes live in native/optional-skills.patch; no binary rewriting occurs.
The upstream protocol module is also branded from its checksummed source because
its public tool names and UI URIs form part of the existing RelayCore contract.
"""
from __future__ import annotations
import argparse
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import urllib.request
import zipfile

REVISION = "f17cb01df68bd72390bc1c9df363aa9505d1e0c8"
UPSTREAM = "github.com/uvwt/agentdock"
BRANDED = "github.com/uvwt/relaycore"
REPO = Path(__file__).resolve().parents[1]


def run(args, **kw):
    return subprocess.run([str(a) for a in args], check=True, **kw)


def dirhash(z):
    lines = []
    for name in sorted(z.namelist()):
        if not name.endswith("/"):
            lines.append(hashlib.sha256(z.read(name)).hexdigest() + "  " + name + "\n")
    return "h1:" + base64.b64encode(hashlib.sha256("".join(lines).encode()).digest()).decode()


def unpack(z, destination, prefix=""):
    for name in z.namelist():
        if prefix and not name.startswith(prefix):
            raise RuntimeError("archive member has unexpected prefix")
        relative = Path(name[len(prefix):])
        if relative.is_absolute() or ".." in relative.parts:
            raise RuntimeError("unsafe archive path")
        target = destination / relative
        if name.endswith("/"):
            target.mkdir(parents=True, exist_ok=True)
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(z.read(name))


def brand_tree(root):
    pairs = ((b"agentdock", b"relaycore"), (b"AgentDock", b"RelayCore"),
             (b"AGENTDOCK", b"RELAYCORE"), (b"agentDock", b"relayCore"))
    suffixes = {".go", ".mod", ".sum", ".json", ".yaml", ".yml", ".html", ".js", ".css", ".md", ".txt"}
    for path in root.rglob("*"):
        if path.is_file() and (path.suffix in suffixes or path.name == "go.mod"):
            data = path.read_bytes()
            for before, after in pairs:
                data = data.replace(before, after)
            path.write_bytes(data)
    command = root / "cmd" / "agentdock"
    if command.exists():
        command.rename(root / "cmd" / "relaycore")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--source-repo", type=Path, required=True, help="local upstream Git repository containing the pinned revision")
    p.add_argument("--work-dir", type=Path, required=True, help="new dedicated build directory (must not contain source)")
    p.add_argument("--go", type=Path, required=True, help="path to Go 1.26.5 go.exe")
    p.add_argument("--output", type=Path, required=True)
    p.add_argument("--baseline", action="store_true", help="build branded unmodified upstream for contract comparison")
    p.add_argument("--test", action="store_true", help="run affected native packages before building")
    a = p.parse_args()
    version = subprocess.check_output([str(a.go), "version"], text=True)
    if "go1.26.5 " not in version:
        raise RuntimeError("expected Go 1.26.5, got " + version.strip())
    work = a.work_dir.resolve()
    source = work / "source"
    if work.exists() and any(work.iterdir()):
        raise RuntimeError("refusing to reuse a nonempty build directory: " + str(work))
    work.mkdir(parents=True, exist_ok=True)
    archive = subprocess.check_output(["git", "-C", str(a.source_repo), "archive", "--format=zip", REVISION])
    with zipfile.ZipFile(io.BytesIO(archive)) as z:
        unpack(z, source)
    protocol = UPSTREAM + "-protocol"
    module_text = (source / "go.mod").read_text()
    pv = re.search(re.escape(protocol) + r"\s+(\S+)", module_text).group(1)
    expected = re.search(re.escape(protocol + " " + pv) + r" (h1:\S+)", (source / "go.sum").read_text()).group(1)
    url = "https://proxy.golang.org/" + protocol + "/@v/" + pv + ".zip"
    with urllib.request.urlopen(url, timeout=60) as response:
        payload = response.read()
    with zipfile.ZipFile(io.BytesIO(payload)) as z:
        if dirhash(z) != expected:
            raise RuntimeError("protocol source checksum mismatch")
        unpack(z, work / "protocol", protocol + "@" + pv + "/")
    if not a.baseline:
        patch = REPO / "native" / "optional-skills.patch"
        if not patch.is_file():
            raise RuntimeError("native source patch not found: " + str(patch))
        patch_bytes = patch.read_bytes()
        patch_snapshot = work / "applied.patch"
        patch_snapshot.write_bytes(patch_bytes)
        # The documented build directory may be inside the Studio checkout. Without
        # an independent worktree, git apply can skip paths outside its current prefix.
        run(["git", "init", "--quiet", str(source)])
        run(["git", "apply", "--check", str(patch_snapshot)], cwd=source)
        run(["git", "apply", str(patch_snapshot)], cwd=source)
    brand_tree(source)
    brand_tree(work / "protocol")
    with (source / "go.mod").open("a", encoding="utf-8") as f:
        f.write("\nreplace " + BRANDED + "-protocol => ../protocol\n")
    env = dict(os.environ)
    env.update({"CGO_ENABLED": "0", "GOOS": "windows", "GOARCH": "amd64", "GOAMD64": "v1", "GOTOOLCHAIN": "local"})
    if a.test:
        run([a.go, "test", "./internal/tool/skill", "./internal/app", "./internal/skill/state"], cwd=source, env=env)
    a.output.resolve().parent.mkdir(parents=True, exist_ok=True)
    run([a.go, "build", "-trimpath", "-buildvcs=false", "-o", a.output.resolve(), "./cmd/relaycore"], cwd=source, env=env)
    evidence = {"upstream_revision": REVISION, "go_version": version.strip(), "baseline": a.baseline,
                "patch_sha256": None if a.baseline else hashlib.sha256(patch_bytes).hexdigest(),
                "protocol_version": pv, "protocol_checksum": expected,
                "branding": "source-only agentdock/AgentDock/AGENTDOCK/agentDock to relaycore/RelayCore/RELAYCORE/relayCore",
                "output_sha256": hashlib.sha256(a.output.read_bytes()).hexdigest()}
    (work / "build-receipt.json").write_text(json.dumps(evidence, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(evidence, indent=2))


if __name__ == "__main__":
    main()
