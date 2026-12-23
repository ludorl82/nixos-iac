// Renders the request bodies qwen4's warm-up replays (see qwen4-warm-render.sh).
//
//   node qwen4-warm-render.mjs site <worker index.mjs> <grounding.json>
//   node qwen4-warm-render.mjs opencode <captured body.json>
//
// Prints one JSON body on stdout. Each body is the caller's own request, cut
// down to what never changes between two of its calls (the system prompt and
// the tools), asked for one token, and pinned to the caller's slot.
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const SLOT = { site: 0, ha: 1, opencode: 2 };
const [kind, a, b] = process.argv.slice(2);
const pinned = (body) => ({ ...body, id_slot: SLOT[kind], stream: false, max_tokens: 1, cache_prompt: true });

if (kind === "site") {
  const worker = await import(pathToFileURL(a).href);
  const grounding = JSON.parse(readFileSync(b, "utf8"));
  const system = worker.buildSystem(grounding);
  if (typeof system !== "string" || system.length < 2000) throw new Error("site prompt too short to be real");
  // The Worker's own request shape (askLocal): same model, same reasoning
  // setting, the system message first.
  console.log(JSON.stringify(pinned({
    model: "qwen4",
    reasoning_effort: "none",
    messages: [{ role: "system", content: system }, { role: "user", content: "ok" }],
  })));
} else if (kind === "opencode") {
  const body = JSON.parse(readFileSync(a, "utf8"));
  const system = (body.messages ?? []).filter((m) => m.role === "system");
  if (!Array.isArray(body.tools) || !body.tools.length || !system.length) throw new Error("not OpenCode's main request");
  const { stream_options: _dropped, ...rest } = body;
  console.log(JSON.stringify(pinned({ ...rest, messages: [...system, { role: "user", content: "ok" }] })));
} else {
  throw new Error(`unknown kind: ${kind}`);
}
