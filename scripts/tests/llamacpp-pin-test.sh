#!/usr/bin/env bash
# llamacpp-pin.py: the Sunday job moves bob's chat to a new llama.cpp release only
# when it is a numbered one, newer, measured by the bench, and has an image.
# No network: the release and the bench file are local files, the digest is given.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fails=0
chk() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
OLD=sha256:$(printf 'a%.0s' $(seq 64)); NEW=sha256:$(printf 'b%.0s' $(seq 64))
pins() { cat > "$W/pins.nix" <<P
{
  k3s = {
    version = "1.37.2+k3s1";
  };
  llamacpp = {
    version = "v1.2.0";
    digest = "$OLD";
  };
}
P
}
release() { echo "{\"tag_name\": \"$1\"}" > "$W/release.json"; }
bench() { echo "{\"mesures\": [{\"moteur\": \"llamacpp\", \"version\": \"$1\", \"modele\": \"$2\", \"config\": \"$3\", \"statut\": \"$4\"}]}" > "$W/bench.json"; }
run() { out=$(LLAMACPP_RELEASE_URL="file://$W/release.json" LLAMACPP_BENCH_URL="file://$W/bench.json" LLAMACPP_TEST_DIGEST="${DIGEST-$NEW}" \
              python3 "$HERE/llamacpp-pin.py" "$W/pins.nix" 2>&1); rc=$?; }
same() { grep -q 'version = "v1.2.0";' "$W/pins.nix" && grep -q "$OLD" "$W/pins.nix"; }

pins; release v1.2.0; bench v1.2.0 qwen4-35b-a3b 3x3060 ok; run
chk "same release: nothing moves" '[ $rc = 0 ] && same && echo "$out" | grep -q "is the latest"'

pins; release v1.3.0; bench v1.3.0 qwen4-35b-a3b 3x3060 ok; run
chk "newer release, measured: version and digest move" '[ $rc = 0 ] && grep -q "version = \"v1.3.0\";" "$W/pins.nix" && grep -q "$NEW" "$W/pins.nix" && ! grep -q "$OLD" "$W/pins.nix"'
chk "the other pins are untouched" 'grep -q "version = \"1.37.2+k3s1\";" "$W/pins.nix"'

pins; release v1.10.0; bench v1.10.0 qwen4-35b-a3b 3x3060 ok; run
chk "v1.10.0 is newer than v1.2.0 (numbers, not text)" 'grep -q "version = \"v1.10.0\";" "$W/pins.nix"'

pins; release v1.3.0; bench v1.2.0 qwen4-35b-a3b 3x3060 ok; run
chk "newer release the bench has not measured: stays" '[ $rc = 0 ] && same && echo "$out" | grep -q "bench has no good"'

pins; release v1.3.0; bench v1.3.0 qwen4-35b-a3b 3x3060 echec; run
chk "newer release, failed on the bench: stays" '[ $rc = 0 ] && same'

pins; release v1.3.0; bench v1.3.0 qwen4-35b-a3b 1x3060 ok; run
chk "measured on other cards only: stays" '[ $rc = 0 ] && same'

pins; release b13500; bench b13500 qwen4-35b-a3b 3x3060 ok; run
chk "a bNNNNN build is never followed" '[ $rc = 0 ] && same && echo "$out" | grep -q "not a numbered"'

pins; release v1.1.9; bench v1.1.9 qwen4-35b-a3b 3x3060 ok; run
chk "an older release never moves the pin back" '[ $rc = 0 ] && same'

pins; release v1.3.0; bench v1.3.0 qwen4-35b-a3b 3x3060 ok; DIGEST="" run
chk "no image yet: stays" '[ $rc = 0 ] && same && echo "$out" | grep -q "no CUDA image"'

pins; rm -f "$W/release.json"; run
chk "release unreadable: exit 1, pin untouched" '[ $rc = 1 ] && same && echo "$out" | grep -q "FAILED"'

echo "{}" > "$W/pins.nix"; release v1.3.0; run
chk "no llamacpp block: exit 1" '[ $rc = 1 ]'

[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
