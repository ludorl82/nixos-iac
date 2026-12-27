#!/usr/bin/env python3
"""decision-jour: the set of the day of the decision models' bench, from the
night's own verdicts. A forced command (hosts/coquille, the bench's key).

The bench (k3s-iac banc-modeles, veille_decision.py, « jour ») asks its
models a handful of fixed cases, and besides them a set that changes every
day. This writes that set: what session A of the night (scripts/night/)
judged last, turned into cases of the bench's use « verdict » (does the code
confirm the sentence of the documentation?).

    Phrase : <the claim, a sentence or a cell of labo/current-state.md>
    Code :
    <the excerpt(s) of the repos the night gave as its proof>

and the expected answer: true for « confirmed », false for « contradicted ».
« unverifiable » has no yes or no and is left out. So is a verdict renewed
without a model (tier 1, « mechanical »): it was a case of an earlier day.

WHAT THE EXPECTED ANSWER IS WORTH. It is qwen4's verdict, held by the night's
mechanical guards (night-mcp.py): every value of a « confirmed » is in its
proof, the proof of a « contradicted » exists as written. It is not a
person's judgement, and the night has been wrong on « contradicted » before
(scripts/night/README.md). The bench measures agreement with the night.

Reads only: the newest run-A-* of the night's state that holds verdicts.json
and judged.json (kept seven days by session.sh). Takes no argument and
ignores what the client asked ($SSH_ORIGINAL_COMMAND). Prints ONE line,

    DECISION-JOUR {"date": "AAAA-MM-JJ", "source": "...", "cas": [...]}

« date » is the run's (UTC, from its folder name). No run: « cas » is empty
and the exit code is still 0; the bench then asks nothing. The cases are
lines of a private document: they go to the bench's private bucket and
nowhere else.
"""
import hashlib
import json
import os
import re
import sys

STATE = os.environ.get("DECISION_JOUR_STATE") or os.path.expanduser("~/.local/state/nightly-diagram-sync/night")
MAX_CASES = 60          # the bench drops what is past its own « max_cas »
MAX_TEXT = 1400         # under the bench's « etat_max » (1500)
RUN = re.compile(r"^run-A-(\d{4})(\d{2})(\d{2})T\d{6}Z$")
ANSWERS = {"confirmed": True, "contradicted": False}


def newest_run(state):
    """(folder, date) of the last finished session A, or None."""
    try:
        names = sorted((n for n in os.listdir(state) if RUN.match(n)), reverse=True)
    except OSError:
        return None
    for name in names:
        folder = os.path.join(state, name)
        if all(os.path.isfile(os.path.join(folder, f)) and os.path.getsize(os.path.join(folder, f))
               for f in ("verdicts.json", "judged.json")):
            return folder, "-".join(RUN.match(name).groups())
    return None


def cases(verdicts, judged):
    """One case per claim a model judged yes or no this night, with its proof."""
    texts = {str(c.get("num")): c.get("text") for c in judged if isinstance(c, dict)}
    out = []
    for num, v in verdicts.items():
        text = texts.get(str(num))
        if not isinstance(v, dict) or v.get("status") not in ANSWERS or v.get("mechanical") or not isinstance(text, str):
            continue
        proofs = [p for p in (v.get("proofs") or [v]) if isinstance(p, dict)]
        excerpts = [p["excerpt"].strip() for p in proofs if isinstance(p.get("excerpt"), str) and p["excerpt"].strip()]
        if not text.strip() or not excerpts:
            continue
        state = f"Phrase : {text.strip()}\nCode :\n" + "\n".join(dict.fromkeys(excerpts))
        if len(state) <= MAX_TEXT:
            out.append({"usage": "verdict", "etat": state, "attendu": ANSWERS[v["status"]]})
    return out


def pick(found, seed):
    """At most MAX_CASES: the « false » first (they are the rare ones, half the
    set at most), then the « true », each in an order the run's name fixes."""
    order = lambda c: hashlib.sha256(f"{seed}|{c['etat']}".encode()).hexdigest()
    false = sorted((c for c in found if not c["attendu"]), key=order)[:MAX_CASES // 2]
    true = sorted((c for c in found if c["attendu"]), key=order)[:MAX_CASES - len(false)]
    return false + true


def main():
    out = {"date": None, "source": "verdicts de la nuit (session A)", "cas": []}
    run = newest_run(STATE)
    if run:
        folder, out["date"] = run
        try:
            with open(os.path.join(folder, "verdicts.json")) as f:
                verdicts = json.load(f)
            with open(os.path.join(folder, "judged.json")) as f:
                judged = json.load(f)
            out["cas"] = pick(cases(verdicts, judged), os.path.basename(folder))
        except (OSError, ValueError, AttributeError) as e:
            print(f"decision-jour: {os.path.basename(folder)} unreadable: {e!r}", file=sys.stderr)
            return 1
    print("DECISION-JOUR " + json.dumps(out, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
