#!/usr/bin/env python3
"""Moves pins.nix `llamacpp` (bob's chat server) to llama.cpp's latest numbered release.

Called on Sundays by update-flake-lock.sh, on the clone it is about to push to
`canary`: the bump rides the weekly flake.lock commit and reaches bob at the
promotion, a day later. Three conditions, or the pin stays where it is:

  1. the latest release is a numbered one (v1.2.0), newer than the pin: the
     bNNNNN builds come out at every change merged and are never followed;
  2. its CUDA image exists, and its digest is read from the registry;
  3. the model bench has measured the chat's model on it, on bob's three 3060s,
     and the run was fine (labodeludo.dev/banc/resultats.json). The bench picks
     a new release up the night it comes out, so this waits a few days at most,
     and a release that cannot load qwen4 never reaches the chat.

Usage: llamacpp-pin.py <pins.nix>. Exit 0 = pin moved or rightly left alone
(one line says which), 1 = something could not be read.
"""
import json
import os
import re
import sys
import urllib.error
import urllib.request

RELEASE_URL = os.environ.get("LLAMACPP_RELEASE_URL", "https://api.github.com/repos/ggml-org/llama.cpp/releases/latest")
BENCH_URL = os.environ.get("LLAMACPP_BENCH_URL", "https://labodeludo.dev/banc/resultats.json")
REGISTRY, IMAGE, TAG = "https://ghcr.io", "ggml-org/llama.cpp", "server-cuda12-{version}"
# The bench's reference row for the chat's model: measured again on every release.
BENCH_MODEL, BENCH_CARDS = "qwen4-35b-a3b", "3x3060"
NUMBERED = re.compile(r"^v(\d+)\.(\d+)\.(\d+)$")
VERSION_LINE = re.compile(r'^(\s*version = ")(v\d+\.\d+\.\d+)(";)$', re.M)
DIGEST_LINE = re.compile(r'^(\s*digest = ")(sha256:[0-9a-f]{64})(";)$', re.M)


def get(url, headers=None, method="GET"):
    req = urllib.request.Request(url, headers={"User-Agent": "nixos-iac-llamacpp-pin", **(headers or {})}, method=method)
    return urllib.request.urlopen(req, timeout=30)


def digest(version):
    """The image index digest of that release's CUDA image, None if there is no image (yet)."""
    if "LLAMACPP_TEST_DIGEST" in os.environ:        # the test has no registry
        return os.environ["LLAMACPP_TEST_DIGEST"] or None
    token = json.load(get(f"{REGISTRY}/token?scope=repository:{IMAGE}:pull"))["token"]
    try:
        with get(f"{REGISTRY}/v2/{IMAGE}/manifests/{TAG.format(version=version)}", method="HEAD", headers={
                "Authorization": f"Bearer {token}",
                "Accept": "application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json"}) as r:
            return r.headers.get("Docker-Content-Digest")
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        raise


def measured(version):
    rows = json.load(get(BENCH_URL)).get("mesures", [])
    return any(r.get("moteur") == "llamacpp" and r.get("version") == version and r.get("modele") == BENCH_MODEL
               and r.get("config") == BENCH_CARDS and r.get("statut") == "ok" for r in rows)


def main(path):
    text = open(path).read()
    block = re.search(r"llamacpp = \{(.*?)\};", text, re.S)
    if not block or len(VERSION_LINE.findall(block.group(1))) != 1 or len(DIGEST_LINE.findall(block.group(1))) != 1:
        print(f"llama.cpp pin: no `llamacpp` block with one version and one digest in {path}")
        return 1
    pinned = VERSION_LINE.search(block.group(1)).group(2)
    latest = json.load(get(RELEASE_URL))["tag_name"]
    if not NUMBERED.match(latest):
        print(f"llama.cpp pin: latest release {latest} is not a numbered one, staying on {pinned}")
        return 0
    if tuple(map(int, NUMBERED.match(latest).groups())) <= tuple(map(int, NUMBERED.match(pinned).groups())):
        print(f"llama.cpp pin: {pinned} is the latest numbered release")
        return 0
    if not measured(latest):
        print(f"llama.cpp pin: {latest} is out, but the bench has no good {BENCH_MODEL} run on {BENCH_CARDS} with it yet, staying on {pinned}")
        return 0
    new = digest(latest)
    if not new or not re.fullmatch(r"sha256:[0-9a-f]{64}", new):
        print(f"llama.cpp pin: {latest} has no CUDA image yet, staying on {pinned}")
        return 0
    body = VERSION_LINE.sub(lambda m: m.group(1) + latest + m.group(3), block.group(1))
    body = DIGEST_LINE.sub(lambda m: m.group(1) + new + m.group(3), body)
    open(path, "w").write(text[:block.start(1)] + body + text[block.end(1):])
    print(f"llama.cpp pin: {pinned} -> {latest} ({new[:19]})")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1]))
    except (OSError, ValueError, KeyError) as e:
        print(f"llama.cpp pin: check FAILED, pin left as it is: {e!r}")
        sys.exit(1)
