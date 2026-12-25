#!/usr/bin/env python3
"""Lay a night job's summary out for a phone.

The night jobs (docs-and-drawings.sh, daily-bob-sync.sh) collect one summary
line per step and used to send them to ntfy joined by "; " — one paragraph of
counters, paths and fifty workload names, read on a phone at 6 in the morning.
The summary lines themselves stay as they are (the log, the Kuma message and
the tests read them); this only changes how the ntfy BODY is laid out:

  - one item per line, a failed one marked and moved to the top;
  - the letter prefix dropped (the title already names the letter);
  - a long parenthesis unfolded under its item, a long list cut to its first
    names with a count of the rest;
  - a commit hash trailing the generated tables said on its own line;
  - the "nothing moved" items gathered on one line;
  - the counters (judged=… sent=…) and the traces path last, on their own.

stdin: one summary line per line. stdout: the body. Nothing in, nothing out.
It only rearranges: the full text is still in the job log.
"""
import re
import sys

# the words a failing summary line carries (the union of both drivers' lists)
FAILED = re.compile(
    r"FAILED|failed|REFUSED|unreachable|WARNING|échec|DIED|died|could not build|"
    r"cannot fetch|cannot compare|no pull request|wrote no|could not merge"
)
LETTER = re.compile(r"^(?:(?:seed, )?[A-F](?:[+/, ]+[A-F])*:\s+)+|^[A-F] (?=[a-z])")
KEYVAL = re.compile(r"^[\w-]+=\S+$")
COMMIT = re.compile(r",\s*([0-9a-f]{7,40})$")
UNCHANGED = re.compile(r"^([\w.-]+): unchanged$")
LIST_MAX = 5        # names kept from a long comma list
FOLD_AT = 70        # an item longer than this has its parenthesis unfolded
BODY_MAX = 3000     # ntfy cuts a message at 4096 bytes


def split_top(text, sep):
    """Split on sep, but never inside parentheses."""
    parts, depth, start, i = [], 0, 0, 0
    while i < len(text):
        c = text[i]
        if c == "(":
            depth += 1
        elif c == ")":
            depth = max(0, depth - 1)
        elif depth == 0 and text.startswith(sep, i):
            parts.append(text[start:i])
            i += len(sep)
            start = i
            continue
        i += 1
    parts.append(text[start:])
    return [p.strip() for p in parts if p.strip()]


def short_list(text):
    """Cut a long comma list to its first names."""
    head, colon, tail = text.partition(": ")
    body = tail if colon else text
    names = [n.strip() for n in body.split(",") if n.strip()]
    if len(names) <= LIST_MAX:
        return text
    kept = ", ".join(names[:LIST_MAX])
    return f"{head + colon if colon else ''}{kept}, +{len(names) - LIST_MAX} autres"


def unfold(item):
    """A long "head (a ; b ; c)" becomes the head and one indented line each."""
    if not item.endswith(")") or (len(item) <= FOLD_AT and ";" not in item):
        return [short_list(item) if item.count(",") > LIST_MAX else item]
    depth = 0
    for i in range(len(item) - 1, -1, -1):
        if item[i] == ")":
            depth += 1
        elif item[i] == "(":
            depth -= 1
            if depth == 0:
                break
    else:
        return [item]
    head, inner = item[:i].strip(), item[i + 1:-1].strip()
    if not head or not inner:
        return [item]
    subs = [s.strip() for s in re.split(r"\s*;\s*", inner) if s.strip()]
    return [head] + ["    " + short_list(s) for s in subs]


def main():
    failed, plain, unchanged, counters, traces, seen = [], [], [], [], [], set()
    extra = []
    for raw in sys.stdin:
        for part in split_top(raw.strip(), "; "):
            # "… reconciled (sha) — judged=1 sent=2": the counters leave the item
            pieces = split_top(part, " — ")
            if len(pieces) > 1 and all(KEYVAL.match(t) for t in pieces[-1].split()):
                part, tail = " — ".join(pieces[:-1]), pieces[-1].split()
            else:
                tail = []
            item = LETTER.sub("", part).strip(" —;")
            # "…: regenerated (…), 1a2b3c4": the tables' commit, said apart
            m = COMMIT.search(item)
            if m:
                item, sha = item[:m.start()], m.group(1)
                extra.append(f"tables : commit {sha}")
            tokens = item.split()
            if tokens and all(KEYVAL.match(t) for t in tokens):
                tail, item = tokens + tail, ""
            for t in tail:
                (traces if t.startswith("traces=") else counters).append(t)
            if not item or item in seen:
                continue
            seen.add(item)
            m = UNCHANGED.match(item)
            if m:
                unchanged.append(m.group(1))
            elif FAILED.search(item):
                failed.append(item)
            else:
                plain.append(item)

    out = []
    for item in failed:
        lines = unfold(item)
        out.append("❌ " + lines[0])
        out.extend(lines[1:])
    for item in plain:
        lines = unfold(item)
        out.append("• " + lines[0])
        out.extend(lines[1:])
    out.extend("• " + e for e in extra)
    if unchanged:
        out.append("• sans changement : " + ", ".join(unchanged))
    if counters:
        out.append("")
        out.append("mesures : " + " ".join(counters))
    for t in traces:
        out.append("traces : " + t.split("=", 1)[1])

    body, size = [], 0
    for line in out:
        size += len(line.encode()) + 1
        if size > BODY_MAX:
            body.append("… (la suite dans le journal du job)")
            break
        body.append(line)
    if body:
        print("\n".join(body))


if __name__ == "__main__":
    main()
