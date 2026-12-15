#!/usr/bin/env python3
"""State of the ChatGPT plan and Codex sessions for chatgpt.lua, as TSV lines.

  chatgpt-status.py          running + recent sessions
  chatgpt-status.py full     also account, plan limits and models (asks OpenAI)
  chatgpt-status.py poll     running sessions only, instant when there are none
  chatgpt-status.py rename ID NAME
  chatgpt-status.py history  every closed session, as lines for sessionhistory.lua
  chatgpt-status.py import CLAUDE_ID   copy a Claude Code session into Codex
  chatgpt-status.py export CODEX_ID    copy a Codex session into Claude Code
                                       both print "OK new-id folder" or "E message"

  A  in|out|missing  plan                  signed in? Codex installed?
  L  used%  window minutes  reset (epoch)  one line per plan limit
  M  model  display name
  S  pid  busy|wait|idle  id  cwd  name  updated      running in a terminal
  R  id  cwd  name  updated                            recent, not running
  E  message

Talks JSON-RPC to Codex's background service when it runs (only that one knows
whether a session is working or waiting), else to a short-lived app-server.
"""
import base64, glob, hashlib, json, os, re, shutil, signal, socket, struct, subprocess, sys, uuid
from datetime import datetime, timezone

TIMEOUT = 15
CLAUDE = os.path.expanduser("~/.claude/projects")
HOME = os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex")


def out(*f):
    print("\t".join(" ".join(str("" if x is None else x).split()) for x in f))


class Daemon:
    """WebSocket client on the service's unix socket."""

    def __init__(self):
        s = self.s = socket.socket(socket.AF_UNIX)
        s.settimeout(TIMEOUT)
        s.connect(HOME + "/app-server-control/app-server-control.sock")
        key = base64.b64encode(os.urandom(16)).decode()
        s.sendall(("GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
                   "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                   f"Sec-WebSocket-Key: {key}\r\n\r\n").encode())
        self.f = s.makefile("rb")
        if b" 101 " not in self.f.readline():
            raise OSError("no websocket")
        while self.f.readline() not in (b"\r\n", b""):
            pass

    def _frame(self, op, data):
        n, mask = len(data), os.urandom(4)
        head = bytes([0x80 | op, 0x80 | (n if n < 126 else 126 if n < 65536 else 127)])
        head += b"" if n < 126 else struct.pack("!H", n) if n < 65536 else struct.pack("!Q", n)
        self.s.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def send(self, text):
        self._frame(1, text.encode())

    def recv(self):
        buf = b""
        while True:
            h = self.f.read(2)
            if len(h) < 2:
                raise OSError("closed")
            n = h[1] & 127
            if n > 125:
                n = int.from_bytes(self.f.read(2 if n == 126 else 8), "big")
            data, op = self.f.read(n), h[0] & 15
            if op == 8:
                raise OSError("closed")
            if op == 9:
                self._frame(10, data)
            elif op < 3:
                buf += data
                if h[0] & 0x80:
                    return buf.decode()

    def close(self):
        self.s.close()


class Spawned:
    def __init__(self):
        self.p = subprocess.Popen(["codex", "app-server"], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)

    def send(self, text):
        self.p.stdin.write(text + "\n")
        self.p.stdin.flush()

    def recv(self):
        line = self.p.stdout.readline()
        if not line:
            raise OSError("codex app-server exited")
        return line

    def close(self):
        self.p.kill()
        self.p.wait()


def ask(conn, calls):
    """Send all calls at once, return {method: result or {'error': ...}}."""
    conn.send(json.dumps({"id": 0, "method": "initialize", "params": {
        "clientInfo": {"name": "somewm-bar", "version": "1"}}}))
    conn.send(json.dumps({"method": "initialized"}))
    for i, (method, params) in enumerate(calls, 1):
        conn.send(json.dumps({"id": i, "method": method, "params": params}))
    res = {}
    while len(res) < len(calls):
        m = json.loads(conn.recv())
        if m.get("id") and "method" not in m:
            res[calls[m["id"] - 1][0]] = m.get("result") or {"error": m.get("error")}
    return res


def terminals():
    """Interactive codex processes: [(pid, cwd)], newest first."""
    found = []
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open(f"/proc/{pid}/comm") as f:
                if f.read().strip() != "codex":
                    continue
            with open(f"/proc/{pid}/cmdline") as f:
                argv = f.read().split("\0")
            with open(f"/proc/{pid}/stat") as f:
                stat = f.read().rsplit(")", 1)[1].split()
            if int(stat[4]) == 0 or {"exec", "app-server", "login", "logout"} & set(argv[1:]):
                continue
            found.append((int(stat[19]), int(pid), os.readlink(f"/proc/{pid}/cwd")))
        except (OSError, IndexError, ValueError):
            pass
    return [(pid, cwd) for _, pid, cwd in sorted(found, reverse=True)]


def state(thread):
    st = thread.get("status") or {}
    if st.get("type") == "active":
        return "wait" if st.get("activeFlags") else "busy"
    return "idle"


def list_all(conn):
    """Every interactive thread, newest first (the list comes in pages)."""
    found, cursor = [], None
    while True:
        r = ask(conn, [("thread/list", {"limit": 100, "sortKey": "updated_at", "cursor": cursor})])["thread/list"]
        if r.get("error"):
            raise OSError(r["error"].get("message"))
        found += r.get("data") or []
        cursor = r.get("nextCursor")
        if not cursor:
            return {"thread/list": {"data": found}}


def prompts(path):
    """What the user typed in a thread, from its transcript."""
    found = []
    try:
        with open(path or "", errors="replace") as f:
            for line in f:
                if '"user_message"' in line:
                    p = json.loads(line).get("payload") or {}
                    if p.get("type") == "user_message" and p.get("message"):
                        found.append(p["message"])
    except (OSError, ValueError, AttributeError):
        pass
    return found


def connect(work):
    """Run work(conn) on the background service, else on a spawned app-server."""
    err = None
    for kind in (Daemon, Spawned):
        conn = None
        try:
            conn = kind()
        except OSError as e:
            err = e
            continue
        try:
            return work(conn)
        finally:
            conn.close()
    raise OSError(err)


def call(conn, method, params):
    r = ask(conn, [(method, params)])[method]
    if r.get("error"):
        raise OSError(r["error"].get("message"))
    return r


def import_claude(sid):
    """Claude Code -> Codex, with Codex's own importer."""
    paths = glob.glob(f"{CLAUDE}/*/{glob.escape(sid)}.jsonl")
    if not paths:
        raise OSError("this Claude session has no transcript yet")
    path, cwd, custom, ai = paths[0], "", "", ""
    folder = os.path.basename(os.path.dirname(path))
    with open(path, errors="replace") as f:
        for line in f:
            if '"cwd"' not in line and "-title" not in line[:30]:
                continue
            try:
                d = json.loads(line)
            except ValueError:
                continue
            custom, ai = d.get("customTitle") or custom, d.get("aiTitle") or ai
            here = d.get("cwd") or ""
            if here and (not cwd or re.sub(r"[^A-Za-z0-9]", "-", cwd) != folder):
                cwd = here
    title = custom or ai or None

    def digest():
        with open(path, "rb") as f:
            return hashlib.file_digest(f, "sha256").hexdigest()

    def known(states):
        """The thread made from this transcript, if it has its latest messages."""
        try:
            with open(HOME + "/external_agent_session_imports.json") as f:
                return next((r["imported_thread_id"] for r in json.load(f)["records"]
                             if r["source_path"] == path and r["content_sha256"] in states), None)
        except (OSError, ValueError, KeyError):
            return None

    def work(conn, path=path):
        started = call(conn, "externalAgentConfig/import", {"migrationItems": [{
            "itemType": "SESSIONS", "description": "Claude Code session", "cwd": None,
            "details": {"sessions": [{"path": path, "cwd": cwd, "title": title}]}}]})
        while True:
            m = json.loads(conn.recv())
            p = m.get("params") or {}
            if m.get("method") == "externalAgentConfig/import/completed" and p.get("importId") == started["importId"]:
                break
        for r in p["itemTypeResults"]:
            for bad in r["failures"]:
                raise OSError(bad["message"])
            for good in r["successes"]:
                return good["target"]

    before = digest()
    tid = connect(work)
    tid = known((before, digest()))
    if not tid:
        # Continued in Codex since the last import: Codex then keeps its thread
        # and skips what is new in Claude. A copy under another name gives a
        # second thread, so both continuations survive.
        copy = f"{os.path.dirname(path)}/{uuid.uuid4()}.jsonl"
        try:
            shutil.copyfile(path, copy)
            tid = connect(lambda conn: work(conn, copy))
        finally:
            if os.path.exists(copy):
                os.remove(copy)
    if not tid:
        raise OSError("Codex did not import the session")
    return tid, cwd


def clip(s, n=4000):
    s = (s or "").strip()
    return s if len(s) <= n else s[:n // 2] + "\n[...]\n" + s[-n // 2:]


def plain(v):
    """Text of a message or tool payload: a string, or a list of text parts."""
    if isinstance(v, list):
        return "\n".join(plain(x) for x in v)
    if isinstance(v, dict):
        return v["text"] if isinstance(v.get("text"), str) else "[%s]" % v.get("type", "data")
    return "" if v is None else str(v)


def from_transcript(path):
    """[(role, text, epoch)] from a Codex transcript, tool calls included (the
    app-server's history leaves those out)."""
    found = []
    with open(path) as f:
        for line in f:
            try:
                d = json.loads(line)
            except ValueError:
                continue   # last line of a session that is being written
            p = d.get("payload") or {}
            t, role, text = p.get("type"), "assistant", ""
            if d["type"] == "event_msg" and t == "user_message":
                # the matching response_item also carries injected context
                role, text = "user", p.get("message") or "[image]"
            elif d["type"] == "event_msg" and t == "thread_rolled_back":
                asked = [i for i, m in enumerate(found) if m[0] == "user"]
                n = p.get("num_turns") or 0
                if n:
                    del found[asked[-n] if n <= len(asked) else 0:]
            elif d["type"] != "response_item":
                continue
            elif t == "message" and p.get("role") == "assistant":
                text = plain(p.get("content"))
            elif t.endswith("_output"):
                text = "[Codex tool result]\n" + clip(plain(p.get("output")))
            elif t.endswith("_call"):
                what = p.get("arguments") or p.get("input") or p.get("action") or ""
                text = "[Codex tool call: %s]\n%s" % (p.get("name") or t[:-5],
                                                     clip(what if isinstance(what, str) else json.dumps(what)))
            if text.strip():
                at = datetime.fromisoformat(d["timestamp"].replace("Z", "+00:00")).timestamp()
                found.append((role, text, at))
    return found


def from_turns(turns, created):
    """The same from the app-server's history: messages only."""
    found = []
    for turn in turns:
        for it in turn.get("items") or []:
            role = "user" if it.get("type") == "userMessage" else "assistant"
            text = plain(it.get("content")) if role == "user" else it.get("text") or ""
            if text.strip():
                found.append((role, text, turn.get("startedAt") or created))
    return found


def export_codex(tid):
    """Codex -> Claude Code: write a transcript that `claude --resume` opens."""
    def work(conn):
        thread = call(conn, "thread/read", {"threadId": tid})["thread"]
        turns, cursor = [], None
        while True:
            r = call(conn, "thread/turns/list", {"threadId": tid, "itemsView": "full",
                                                 "sortDirection": "asc", "limit": 50, "cursor": cursor})
            turns += r.get("data") or []
            cursor = r.get("nextCursor")
            if not cursor:
                return thread, turns
    thread, turns = connect(work)

    said = from_turns(turns, thread["createdAt"])
    try:
        full = from_transcript(thread.get("path") or "")
        if sum(m[0] == "user" for m in full) >= sum(m[0] == "user" for m in said):
            said = full
    except (OSError, ValueError, KeyError, AttributeError):
        pass
    messages = []   # [role, [text, ...], epoch]
    for role, t, at in said:
        t = t.replace("<EXTERNAL SESSION IMPORTED>", "")
        if not t.strip():
            continue
        if messages and messages[-1][0] == role:
            messages[-1][1].append(t)
        else:
            messages.append([role, [t], at])
    if not any(m[0] == "user" for m in messages):
        raise OSError("this Codex session has no messages yet")

    sid, cwd, parent, lines = str(uuid.uuid4()), thread["cwd"], None, []
    for role, texts, at in messages:
        stamp = datetime.fromtimestamp(at, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        msg = {"role": role, "content": [{"type": "text", "text": t} for t in texts]}
        if role == "assistant":
            msg.update(id="msg_" + uuid.uuid4().hex, type="message", model="codex", stop_reason="end_turn",
                       stop_sequence=None, usage={"input_tokens": 0, "output_tokens": 0})
        me = str(uuid.uuid4())
        lines.append({"parentUuid": parent, "isSidechain": False, "type": role, "message": msg, "uuid": me,
                      "timestamp": stamp, "userType": "external", "entrypoint": "cli", "cwd": cwd,
                      "sessionId": sid, "version": "2.1.0", "gitBranch": ""})
        parent = me
    title = thread.get("name") or (thread.get("preview") or "Codex session")[:80]
    lines.append({"type": "custom-title", "customTitle": " ".join(title.split()), "sessionId": sid})
    folder = f"{CLAUDE}/" + re.sub(r"[^A-Za-z0-9]", "-", cwd)
    os.makedirs(folder, mode=0o700, exist_ok=True)
    with open(os.open(f"{folder}/{sid}.jsonl", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
        f.writelines(json.dumps(x, ensure_ascii=False, separators=(",", ":")) + "\n" for x in lines)
    return sid, cwd


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    full = mode == "full"
    if not shutil.which("codex"):
        return out("A", "missing")
    if mode in ("import", "export"):
        signal.alarm(60)   # long sessions take a while
        try:
            return out("OK", *(import_claude if mode == "import" else export_codex)(sys.argv[2]))
        except (OSError, KeyError, ValueError) as e:
            return out("E", e)
    running = terminals()
    if mode == "poll" and not running:
        return
    calls = [("thread/list", {"limit": 12, "sortKey": "updated_at"})]
    if full:
        calls += [("account/read", {}), ("account/rateLimits/read", None), ("model/list", {})]
    if mode == "rename":
        calls = [("thread/name/set", {"threadId": sys.argv[2], "name": sys.argv[3]})]
    res = None
    for kind in (Daemon, Spawned):
        conn = None
        try:
            conn = kind()
            res = list_all(conn) if mode == "history" else ask(conn, calls)
            break
        except OSError as e:
            err = e
        finally:
            if conn:
                conn.close()
    if res is None and mode == "history":
        sys.exit(str(err))
    if res is None:
        return out("E", err)

    if mode == "rename":
        error = res["thread/name/set"].get("error")
        return out("E", error.get("message")) if error else None
    if full:
        acc = (res["account/read"] or {}).get("account")
        out("A", "in" if acc else "out", (acc or {}).get("planType"))
        lim = res["account/rateLimits/read"]
        if acc and lim.get("error"):
            out("E", lim["error"].get("message"))
        snap = lim.get("rateLimits") or {}
        for w in (snap.get("primary"), snap.get("secondary")):
            if w:
                out("L", w["usedPercent"], w.get("windowDurationMins"), w.get("resetsAt"))
        for m in (res["model/list"].get("data") or []):
            if not m.get("hidden"):
                out("M", m["model"], m["displayName"])

    threads = res["thread/list"].get("data") or []
    used = set()
    for pid, cwd in running:
        # several terminals in one folder: loaded threads first, newest first
        mine = [t for t in threads if t["cwd"] == cwd and t["id"] not in used]
        mine.sort(key=lambda t: (t.get("status") or {}).get("type") == "notLoaded")
        t = mine[0] if mine and (mine[0].get("status") or {}).get("type") != "notLoaded" else None
        if t:
            used.add(t["id"])
        t = t or {}
        if mode != "history":
            out("S", pid, state(t), t.get("id"), cwd,
                t.get("name") or t.get("preview", "")[:80] or "new session", t.get("updatedAt"))
    if mode == "history":
        for t in threads:
            if t["id"] not in used:
                asked = prompts(t.get("path")) or [t.get("preview") or "-"]
                out(t["id"], t["updatedAt"], "v" if t.get("source") == "vscode" else "t", t["cwd"],
                    t.get("name") or t.get("preview", "")[:80] or "untitled", asked[-1][:200], " ".join(asked)[:6000])
        return
    for t in threads:
        if mode != "poll" and t["id"] not in used:
            out("R", t["id"], t["cwd"], t.get("name") or t.get("preview", "")[:80], t["updatedAt"])


if __name__ == "__main__":
    signal.alarm(TIMEOUT)   # never hang around
    main()
