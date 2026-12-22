"""Tag each tmux window that runs OpenCode with its session id.

Run INSIDE the console container by console-claude-snapshot, before it writes
the window manifest. Claude Code windows carry @claude_session_id from the
moment they are created; an OpenCode window is opened by hand with a bare
`opencode`, which only then creates its session. So the id is found after the
fact and kept on the window as @opencode_session_id, where the snapshot reads
it like the other.

The session of a window is the one OpenCode holds in the window's directory,
created since the window's process started, most recently used. A window
restored with `opencode -s <id>` created nothing since it started: no
candidate, and the id it was restored with stays. A window that went back to
its shell loses the tag, so a cold boot does not reopen OpenCode in it.

Read-only towards OpenCode; writes tmux window options and nothing else.
"""
import json
import os
import subprocess

TMUX = ["tmux", "-L", "console"]
OPENCODE = os.path.expanduser("~/.local/bin/opencode")
FORMAT = "#{window_id}|#{pane_pid}|#{pane_current_command}|#{@opencode_session_id}|#{pane_current_path}"


def run(cmd, timeout=30, cwd=None):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                          cwd=cwd, stdin=subprocess.DEVNULL)


def windows():
    out = run(TMUX + ["list-windows", "-t", "claude", "-F", FORMAT])
    if out.returncode != 0:
        return []
    rows = []
    for line in out.stdout.splitlines():
        parts = line.split("|", 4)
        if len(parts) == 5:
            rows.append(dict(zip(("id", "pid", "command", "tag", "path"), parts)))
    return rows


def sessions(path):
    """OpenCode's sessions as seen from `path`: the listing is per project, so
    it is asked from the window's own directory."""
    try:
        out = run([OPENCODE, "session", "list", "--format", "json"], timeout=60, cwd=path)
    except (OSError, subprocess.SubprocessError):
        return None
    if out.returncode != 0:
        return None
    try:
        data = json.loads(out.stdout or "[]")
    except ValueError:
        return None
    return data if isinstance(data, list) else None


def started(pid):
    try:
        return os.stat(f"/proc/{int(pid)}").st_ctime
    except (OSError, ValueError):
        return None


def pick(listing, path, since):
    """The session for a window: same directory, created since, last used."""
    best = None
    for s in listing:
        try:
            created, updated = int(s["created"]) / 1000, int(s["updated"])
        except (KeyError, TypeError, ValueError):
            continue
        sid = s.get("id")
        if not isinstance(sid, str) or not sid.startswith("ses_") or not sid[4:].isalnum():
            continue
        if s.get("directory") != path or created < since - 5:
            continue
        if best is None or updated > best[0]:
            best = (updated, sid)
    return best[1] if best else None


def main():
    rows = windows()
    for w in rows:
        if w["command"] != "opencode" and w["tag"]:
            run(TMUX + ["set-option", "-w", "-u", "-t", w["id"], "@opencode_session_id"])
    live = [w for w in rows if w["command"] == "opencode"]
    if not live:
        return
    listings = {}
    for w in live:
        since = started(w["pid"])
        if since is None:
            continue
        if w["path"] not in listings:
            listings[w["path"]] = sessions(w["path"])
        listing = listings[w["path"]]
        if listing is None:
            continue  # OpenCode did not answer: keep whatever tag is there
        sid = pick(listing, w["path"], since)
        if sid and sid != w["tag"]:
            run(TMUX + ["set-option", "-w", "-t", w["id"], "@opencode_session_id", sid])


if __name__ == "__main__":
    main()
