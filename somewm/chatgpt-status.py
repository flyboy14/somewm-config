#!/usr/bin/env python3
"""State of the ChatGPT plan and Codex sessions for chatgpt.lua, as TSV lines.

  chatgpt-status.py          running + recent sessions
  chatgpt-status.py full     also account, plan limits and models (asks OpenAI)
  chatgpt-status.py poll     running sessions only, instant when there are none
  chatgpt-status.py rename ID NAME
  chatgpt-status.py history  every closed session, as lines for sessionhistory.lua

  A  in|out|missing  plan                  signed in? Codex installed?
  L  used%  window minutes  reset (epoch)  one line per plan limit
  M  model  display name
  S  pid  busy|wait|idle  id  cwd  name  updated      running in a terminal
  R  id  cwd  name  updated                            recent, not running
  E  message

Talks JSON-RPC to Codex's background service when it runs (only that one knows
whether a session is working or waiting), else to a short-lived app-server.
"""
import base64, json, os, shutil, signal, socket, struct, subprocess, sys

TIMEOUT = 15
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


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    full = mode == "full"
    if not shutil.which("codex"):
        return out("A", "missing")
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
