// A stand-in for qwen4 that records what OpenCode sends: every chat request
// is answered "ok" and the one that carries tools (the main request, not the
// title generator) is written to the file given. Exits after 60 s.
import http from "node:http";
import { writeFileSync } from "node:fs";

const [out, port] = process.argv.slice(2);
setTimeout(() => process.exit(0), 60_000);
const chunk = (delta, finish) =>
  `data: ${JSON.stringify({ id: "warm", object: "chat.completion.chunk", choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
http.createServer((req, res) => {
  let body = "";
  req.on("data", (d) => (body += d));
  req.on("end", () => {
    if (req.method !== "POST" || !req.url.endsWith("/chat/completions")) {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ object: "list", data: [{ id: "qwen4", object: "model" }] }));
      return;
    }
    try {
      if (Array.isArray(JSON.parse(body).tools)) writeFileSync(out, body);
    } catch {
      // not JSON: not ours
    }
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.end(chunk({ role: "assistant", content: "ok" }, null) + chunk({}, "stop") + "data: [DONE]\n\n");
  });
}).listen(Number(port), "127.0.0.1");
