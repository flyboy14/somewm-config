#!/usr/bin/env python3
"""Saved Claude Code sessions for sessionhistory.lua, newest first, as TSV:

  id  last activity (epoch)  t|v (terminal / VS Code)  cwd  title  last prompt  all prompts

Reads ~/.claude/projects/*/*.jsonl; unchanged files come from a cache.
Quick-ask / `claude -p` runs (entrypoint sdk-*) are left out.
"""
import glob, json, os, re
from datetime import datetime

ROOT = os.path.expanduser("~/.claude/projects")
CACHE = os.path.expanduser("~/.cache/somewm/claude-history.json")
VERSION = 1
MAX_PROMPTS = 6000   # searchable characters kept per session


def prompt_text(d):
    if d.get("isMeta") or d.get("isSidechain") or d.get("isCompactSummary"):
        return ""
    c = (d.get("message") or {}).get("content")
    if isinstance(c, list):
        c = " ".join(b.get("text", "") for b in c if isinstance(b, dict) and b.get("type") == "text")
    if not isinstance(c, str):
        return ""
    c = re.sub(r"<(system-reminder|ide_[a-z_]+)>.*?</\1>", " ", c, flags=re.S)
    c = " ".join(c.split())
    return "" if c.startswith(("<", "Caveat:", "[Request interrupted")) else c


def parse(path):
    folder = os.path.basename(os.path.dirname(path))
    s = {"id": os.path.basename(path)[:-6], "entry": "", "cwd": "", "title": "", "at": 0}
    custom = ai = ""
    first_cwd = stamp = ""
    prompts = []
    with open(path, errors="replace") as f:
        for line in f:
            m = re.match(r'\{"type":"(custom-title|ai-title)"', line)
            user = '"type":"user"' in line
            if not (m or user or '"type":"assistant"' in line):
                continue
            try:
                d = json.loads(line)
            except ValueError:
                continue
            t = d.get("type")
            if t == "custom-title":
                custom = d.get("customTitle") or custom
            elif t == "ai-title":
                ai = d.get("aiTitle") or ai
            elif t in ("user", "assistant"):
                stamp = d.get("timestamp") or stamp
                s["entry"] = s["entry"] or d.get("entrypoint") or ""
                cwd = d.get("cwd") or ""
                first_cwd = first_cwd or cwd
                # --resume only finds a session from the folder it is filed under
                if not s["cwd"] and re.sub(r"[^A-Za-z0-9]", "-", cwd) == folder:
                    s["cwd"] = cwd
                if t == "user":
                    p = prompt_text(d)
                    if p:
                        prompts.append(p)
    s["cwd"] = s["cwd"] or first_cwd
    if stamp:
        s["at"] = int(datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp())
    s["last"] = prompts[-1][:200] if prompts else ""
    s["title"] = custom or ai or (prompts[0][:80] if prompts else "")
    s["prompts"] = " ".join(prompts)[:MAX_PROMPTS]
    return s


def main():
    try:
        with open(CACHE) as f:
            old = json.load(f)
        old = old["files"] if old.get("version") == VERSION else {}
    except (OSError, ValueError, KeyError, AttributeError):
        old = {}
    files = {}
    for path in glob.glob(ROOT + "/*/*.jsonl"):
        try:
            st = os.stat(path)
            key = [st.st_mtime_ns, st.st_size]
            hit = old.get(path)
            files[path] = hit if hit and hit["key"] == key else {"key": key, "s": parse(path)}
        except OSError:
            continue
    if files != old:
        tmp = "%s.%d" % (CACHE, os.getpid())
        with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            json.dump({"version": VERSION, "files": files}, f)
        os.replace(tmp, CACHE)
    rows = [e["s"] for e in files.values()]
    for s in sorted(rows, key=lambda s: -s["at"]):
        if s["title"] and s["cwd"] and not s["entry"].startswith("sdk"):
            print("\t".join(" ".join(str(x).split()) for x in (
                s["id"], s["at"], "v" if "vscode" in s["entry"] else "t",
                s["cwd"], s["title"], s["last"] or "-", s["prompts"] or "-")))


main()
