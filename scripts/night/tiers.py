#!/usr/bin/env python3
"""tiers.py — the three tiers of the night (scripts/night/README.md, « Les trois étages »).

"Verified" means: an up-to-date verdict, proven by an excerpt that still exists. What costs
model time is what CHANGES, not the size of the document.

  tier 1, MECHANICAL, without a model: a verdict already given, whose claim has not changed, is
      renewed if it checks out again. "confirmed" and "contradicted": EVERY proof excerpt still exists
      as is in its file. "unverifiable": nothing new in the repos about its words
      (the fingerprint is the same).
      It goes back to being judged by a model when it is older than NIGHT_TTL_DAYS days (the safety
      net: a slow rotation, whatever happens) or when the claim is touched by
      tonight's delta (selection.py).
  tier 2, GROUPED: the batch's casefile (casefile.py) first, then the claims, ONE JSON shot.
      Each "confirmed" goes back through the guards of night-mcp.py (excerpt copied as is,
      a proof for EACH value); only those are kept. A "contradicted" or an
      "unverifiable" from this shot is NOT a verdict: a single shot searches too little
      (bench of 2026-12-11: 1 real documentation error out of 4).
  tier 3, the LOOP with tools (session.sh, OpenCode), on everything left of the batch.

    tiers.py mechanical <sel.json> <memory.json> <view> <doc> <verdicts.json> <rest.json> <judged.json>
        → "renewed rotation-renewed"; rest.json = what goes on to the model
    tiers.py grouped <batch.json> <view> <doc> <verdicts.json> <rest.json> <url> <model>
        → "accepted refused"; rest.json = the batch minus the accepted "confirmed"
    tiers.py memorize <memory.json> <verdicts.json> <view> <claims.json>…
        updates the memory: the verdicts given by a model, with what it takes to check them again
        ("confirmed" and "contradicted": their excerpts; "unverifiable": the fingerprint of what
        the repos say about its words)
"""
import datetime, hashlib, importlib.util, json, os, re, sys, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)    # python3 -I does not put the script's directory in sys.path: `import casefile`
TTL = int(os.environ.get("NIGHT_TTL_DAYS", "21"))
NUMBER = re.compile(r"^[ \t]*\d+: ?", re.M)
CASEFILE_BUDGET = int(os.environ.get("NIGHT_CASEFILE_CHARS", "380000"))


def today():
    return os.environ.get("NIGHT_TODAY") or datetime.date.today().isoformat()


def key(a):
    return hashlib.sha256(re.sub(r"\s+", " ", a["text"]).strip().encode()).hexdigest()[:16]


def load_mcp(doc, root, verdicts, claims):
    """night-mcp.py (proof guards) loaded as a module: it reads its environment at import time."""
    os.environ.update(NIGHT_DOC=doc, NIGHT_ROOT=root, NIGHT_SA="0", NIGHT_SB="0", NIGHT_VERDICTS=verdicts,
                      NIGHT_CLAIMS=claims, NIGHT_TOOLS="verdict", NIGHT_LOG=os.devnull)
    spec = importlib.util.spec_from_file_location("night_mcp", os.path.join(HERE, "night-mcp.py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def read_json(p, default):
    try:
        return json.load(open(p)) if os.path.getsize(p) else default
    except (OSError, ValueError):
        return default


def write_json(p, v):
    tmp = p + ".tmp"
    json.dump(v, open(tmp, "w"), ensure_ascii=False, indent=1)
    os.replace(tmp, p)


# --------------------------------------------------------------------- tier 1
def age_days(date):
    try:
        return (datetime.date.fromisoformat(today()) - datetime.date.fromisoformat(date)).days
    except ValueError:
        return 10 ** 6


def mechanical(sel_f, memory_f, view, doc, verdicts_f, rest_f, judged_f):
    sel = read_json(sel_f, [])
    memory = read_json(memory_f, {})
    m = load_mcp(doc, view, verdicts_f, sel_f)
    import casefile
    base = casefile.build_index(view)
    verdicts = read_json(verdicts_f, {})
    rest, judged, rot = [], [], 0      # rot: renewed from the rotation (the cursor advances by as many)
    for a in sel:
        s = memory.get(key(a))
        if a.get("rotation") is not True or not s or age_days(s.get("date", "")) > TTL:
            rest.append(a)
            continue
        status, note = s.get("status", "confirmed"), ""
        proofs = [dict(p) for p in s.get("proofs", [])]
        try:
            if status == "unverifiable":     # the repos said nothing about it; nothing new names them
                if s.get("fingerprint") != casefile.fingerprint(a["text"], base):
                    raise ValueError("a file that names its words has changed")
                note = f"checked mechanically: nothing new in the repos about its words since {s['date']}"
            elif status in ("confirmed", "contradicted"):
                if not proofs:
                    raise ValueError("no proof kept")
                ex = " ".join(m.proof_exists(p) for p in proofs).lower()     # EVERY excerpt still exists
                if status == "confirmed":
                    places = [f"{p.get('repo', '')}/{p.get('path', '')}" for p in proofs]
                    if [v for v in m.values(a["text"]) if not m.proven(v, ex, places)]:
                        raise ValueError("a value is no longer proven")
                note = f"checked mechanically: all the proofs of the excerpt of {s['date']} still exist"
            else:
                raise ValueError("unknown verdict")
        except Exception:
            rest.append(a)
            continue
        v = {"status": status, "note": note, "mechanical": True}
        if proofs:
            v.update({"repo": proofs[0].get("repo", ""), "path": proofs[0].get("path", ""),
                      "excerpt": proofs[0].get("excerpt", ""), "proofs": proofs})
        verdicts[str(a["num"])] = v
        if status != "contradicted":    # a renewed contradiction is ALREADY in Opus's queue: no duplicate
            judged.append(a)
        rot += 1
    write_json(verdicts_f, verdicts)
    write_json(rest_f, rest)
    write_json(judged_f, judged)
    print(rot, rot)


# --------------------------------------------------------------------- tier 2
INSTRUCTIONS = """You check claims from a private infrastructure document (written in French) against excerpts of the lab's code repositories, which are authoritative.
Above: the CASEFILE (excerpts under "=== repo/path (lines a-b of N) ===", numbered lines). Below: the claims.
For EACH claim, one verdict, based on the casefile only:
- "confirmed": the casefile proves EVERY value of the claim (name, number, port, version, direction of a connection). `excerpt` = one or more lines COPIED AS IS from the casefile (without the line number), `repo` and `path` of the file they are in. Several values: add the other excerpts in `proofs` (list of repo/path/excerpt objects).
- "contradicted": the casefile names ANOTHER value for the same thing, or the opposite. A single wrong value is enough. `excerpt` = the line that shows the right value.
- "unverifiable": the casefile says nothing about it. No excerpt.
Never invent an excerpt: copy it. `note`: ONE sentence.
Answer with a SINGLE JSON object: {"verdicts":[{"num":N,"status":"...","repo":"...","path":"...","excerpt":"...","proofs":[],"note":"..."}, ...]} with one element per claim, in order."""


def grouped(batch_f, view, doc, verdicts_f, rest_f, url, model):
    import subprocess
    batch = read_json(batch_f, [])
    casefile_f = rest_f + ".casefile.txt"
    r = subprocess.run([sys.executable, "-I", os.path.join(HERE, "casefile.py"), view, batch_f, str(CASEFILE_BUDGET), casefile_f],
                       capture_output=True, text=True)
    if r.returncode:
        sys.stderr.write("tiers: casefile failed: " + r.stderr[-300:] + "\n")
        write_json(rest_f, batch)
        print("0 0")
        return
    sys.stderr.write("tiers: " + r.stdout.strip() + "\n")
    listing = "\n".join(f"#{x['num']} (l. {x['lines']}): {x['seen']}" for x in batch)
    prompt = f"CASEFILE\n{open(casefile_f).read()}\n\n=====\n{INSTRUCTIONS}\n\nCLAIMS\n{listing}"
    body = {"model": model, "reasoning_effort": "none", "temperature": 0, "seed": 1, "max_tokens": 16000,
            "response_format": {"type": "json_object"}, "messages": [{"role": "user", "content": prompt}]}
    try:
        req = urllib.request.Request(url.rstrip("/") + "/chat/completions", json.dumps(body).encode(),
                                     {"Content-Type": "application/json"})
        rep = json.load(urllib.request.urlopen(req, timeout=int(os.environ.get("NIGHT_GROUPED_TIMEOUT", "900"))))
        verdicts = json.loads(rep["choices"][0]["message"]["content"])["verdicts"]
    except Exception as e:           # bob silent, invalid JSON: the whole batch goes to the loop, as before
        sys.stderr.write(f"tiers: grouped shot failed ({type(e).__name__}: {str(e)[:150]})\n")
        write_json(rest_f, batch)
        print("0 0")
        return
    m = load_mcp(doc, view, verdicts_f, batch_f)
    nums = {x["num"] for x in batch}
    ok, refused = set(), 0
    for a in verdicts if isinstance(verdicts, list) else []:
        try:
            if not isinstance(a, dict) or a.get("status") != "confirmed" or int(a.get("num", 0)) not in nums:
                continue
            if not isinstance(a.get("proofs"), list):
                a["proofs"] = [p for p in a["proofs"] if isinstance(p, dict)] if isinstance(a.get("proofs"), list) else []
            for p in [a] + a["proofs"]:   # the casefile numbers its lines ("117: …"): the model sometimes copies them
                if isinstance(p.get("excerpt"), str):
                    p["excerpt"] = NUMBER.sub("", p["excerpt"])
            m.verdict(a)
            ok.add(int(a["num"]))
        except Exception as e:
            refused += 1
            sys.stderr.write(f"tiers: #{a.get('num') if isinstance(a, dict) else '?'} refused: {str(e)[:160]}\n")
    write_json(rest_f, [x for x in batch if x["num"] not in ok])
    print(len(ok), refused)


# -------------------------------------------------------- second opinion
# 2026-12-31, planted errors: 5 false alarms out of 40 controls, every one a difference of
# WRITING (noTLSVerify for no_tls_verify, ::88 for the whole address) or a detail the proof
# did not speak of. A « contradicted » is what Ludo reads in the morning: a fresh call, that
# sees only the claim and the lines held against it, judges it again. It LABELS (`second`), it
# removes nothing: with the agent told about writing, 1 false alarm was left out of 40 controls,
# and a second opinion that turned « same »/« silent » into « unverifiable » took that one away
# with 2 of the 21 planted errors the first call had rightly caught.
SECOND = """A checker says the CLAIM below, from a private infrastructure document, is CONTRADICTED by the LINES of the lab's repositories quoted under it. Judge that one verdict, from these lines only.
- "wrong": the lines give ANOTHER value for the very thing the claim states: another host, number, port, version, path, or the opposite direction.
- "same": the lines say the same thing in another notation or spelling (noTLSVerify for no_tls_verify, a shortened address, another unit, French for English).
- "silent": the lines do not speak of what the claim states, or the claim only leaves out a detail the lines have.
Answer with a SINGLE JSON object: {"claim_value":"what the claim states","repo_value":"what the lines state for the same thing, or empty","judgement":"wrong|same|silent"}"""


def context(a):
    """Where the claim stands in the document: a table cell (« opt6 ») says nothing alone."""
    seen = str(a.get("seen", ""))
    return f"\n(in the document: {seen})" if seen and seen != a["text"] else ""


def second(claims_f, verdicts_f, url, model):
    claims = {str(a["num"]): a for a in read_json(claims_f, [])}
    verdicts = read_json(verdicts_f, {})
    kept = dropped = 0
    for k, v in verdicts.items():
        if v.get("status") != "contradicted" or k not in claims or v.get("mechanical") or v.get("second"):
            continue
        lines = "\n".join(f"{p.get('repo', '')}/{p.get('path', '')}: {p.get('excerpt', '')}" for p in v.get("proofs") or [v])
        body = {"model": model, "reasoning_effort": "none", "temperature": 0, "seed": 1, "max_tokens": 400,
                "response_format": {"type": "json_object"}, "messages": [{"role": "user", "content":
                    f"{SECOND}\n\nCLAIM\n{claims[k]['text']}{context(claims[k])}\n\nLINES\n{lines}\n\nTHE CHECKER'S REASON\n{v.get('note', '')}"}]}
        try:
            req = urllib.request.Request(url.rstrip("/") + "/chat/completions", json.dumps(body).encode(),
                                         {"Content-Type": "application/json"})
            rep = json.load(urllib.request.urlopen(req, timeout=120))
            j = json.loads(rep["choices"][0]["message"]["content"])
            j = j.get("judgement") if isinstance(j, dict) else None
        except Exception as e:       # bob silent, invalid JSON: the verdict stays as it was
            sys.stderr.write(f"tiers: second opinion failed for #{k} ({type(e).__name__})\n")
            continue
        if j not in ("wrong", "same", "silent"):
            continue
        v["second"] = j
        if j == "wrong":
            kept += 1
        else:                        # it stays « contradicted »: the queue says what the second call thought
            dropped += 1
            sys.stderr.write(f"tiers: #{k} doubted ({j})\n")
    write_json(verdicts_f, verdicts)
    print(kept, dropped)


# --------------------------------------------------------------------- memory
def memorize(memory_f, verdicts_f, view, *claims_fs):
    memory = read_json(memory_f, {})
    verdicts = read_json(verdicts_f, {})
    claims = [a for f in claims_fs for a in read_json(f, [])]
    day, new = today(), 0
    base = None
    for a in claims:
        v = verdicts.get(str(a["num"]))
        if not v or v.get("mechanical"):      # a mechanical renewal keeps the date of a model's last judgement
            continue
        k, st = key(a), v.get("status")
        if st in ("confirmed", "contradicted") and v.get("proofs"):
            memory[k] = {"status": st, "date": day, "proofs": v["proofs"], "note": v.get("note", "")[:200]}
        elif st == "unverifiable":
            if base is None:
                import casefile
                base = (casefile, casefile.build_index(view))
            memory[k] = {"status": st, "date": day, "fingerprint": base[0].fingerprint(a["text"], base[1]),
                         "note": v.get("note", "")[:200]}
        else:
            memory.pop(k, None)
            continue
        new += 1
    for k in [k for k, s in memory.items() if age_days(s.get("date", "")) > 3 * TTL]:   # by then the claim has left the document
        del memory[k]
    write_json(memory_f, memory)
    print(new, len(memory))


if __name__ == "__main__":
    c, args = sys.argv[1], sys.argv[2:]
    {"mechanical": mechanical, "grouped": grouped, "second": second, "memorize": memorize}[c](*args)
