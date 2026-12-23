#!/usr/bin/env bash
# qwen4-warm-render: the bodies bob replays are the callers' own requests,
# pinned to their slot and asking for one token.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
pass=0; fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1 (got '$2', want '$3')"; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

printf 'export function buildSystem(g) { return "PERSONA " + g.persona + " " + "x".repeat(3000); }\n' >"$tmp/worker.mjs"
printf '{"persona":"Bob"}' >"$tmp/grounding.json"
WARM_OUT="$tmp/out" WARM_WORKER="$tmp/worker.mjs" WARM_GROUNDING="$tmp/grounding.json" WARM_SKIP_OPENCODE=1 bash ./qwen4-warm-render.sh 2>/dev/null
ok "site body written" "$(test -s "$tmp/out/0-site.json" && echo yes)" yes
ok "site slot" "$(jq -r .id_slot "$tmp/out/0-site.json")" 0
ok "site one token, not streamed" "$(jq -c '[.max_tokens,.stream,.model,.reasoning_effort]' "$tmp/out/0-site.json")" '[1,false,"qwen4","none"]'
ok "site system first" "$(jq -r '.messages[0].role + " " + .messages[0].content[0:11] + " " + .messages[1].role' "$tmp/out/0-site.json")" "system PERSONA Bob user"
ok "no OpenCode body when skipped" "$(test -e "$tmp/out/2-opencode.json" && echo yes || echo no)" no

# A prompt too short to be the real one is refused, and nothing is written.
printf 'export function buildSystem() { return "short"; }\n' >"$tmp/worker.mjs"
WARM_OUT="$tmp/out2" WARM_WORKER="$tmp/worker.mjs" WARM_GROUNDING="$tmp/grounding.json" WARM_SKIP_OPENCODE=1 bash ./qwen4-warm-render.sh 2>/dev/null
rc=$?
ok "short prompt refused" "$(test -e "$tmp/out2/0-site.json" && echo yes || echo no)" no
ok "never fails its caller" "$rc" 0

# OpenCode: the main request keeps its system prompt and tools, loses the conversation.
printf '%s' '{"model":"qwen4","max_tokens":32000,"stream":true,"stream_options":{"include_usage":true},"tool_choice":"auto","tools":[{"type":"function","function":{"name":"bash"}}],"messages":[{"role":"system","content":"You are opencode"},{"role":"user","content":"a long question"},{"role":"assistant","content":"an answer"}]}' >"$tmp/oc.json"
node ./qwen4-warm-render.mjs opencode "$tmp/oc.json" >"$tmp/oc-out.json"
ok "opencode slot" "$(jq -r .id_slot "$tmp/oc-out.json")" 2
ok "opencode keeps tools" "$(jq -r '.tools[0].function.name + " " + .tool_choice' "$tmp/oc-out.json")" "bash auto"
ok "opencode cut to its prefix" "$(jq -c '[.messages[].role]' "$tmp/oc-out.json")" '["system","user"]'
ok "opencode one token, not streamed" "$(jq -c '[.max_tokens,.stream,has("stream_options")]' "$tmp/oc-out.json")" '[1,false,false]'
# The title generator's request (no tools) is not the one to replay.
printf '%s' '{"model":"qwen4","messages":[{"role":"system","content":"title"}]}' >"$tmp/title.json"
node ./qwen4-warm-render.mjs opencode "$tmp/title.json" >/dev/null 2>&1
rc=$?
ok "title request refused" "$rc" 1

printf '\033[1m%d passed, %d failed\033[0m\n' "$pass" "$fail"
[ "$fail" = 0 ]
