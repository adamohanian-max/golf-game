#!/usr/bin/env python3
"""Live dashboard of every Claude Code agent and subagent on this Mac.

    python3 tools/agent_dashboard/server.py          # http://localhost:8790

Read-only. Sources, all local:
  ~/.claude/sessions/<pid>.json                        which sessions are open, busy or idle
  ~/.claude/projects/**/<session>.jsonl                session transcripts
  ~/.claude/projects/**/<session>/subagents/**/*.jsonl subagent transcripts (+ .meta.json)

Linear is read with a personal API key from $LINEAR_API_KEY or the macOS
Keychain item "agent-dashboard-linear". Without one, linear.local.json (a saved
snapshot, gitignored) is shown and labelled with its date.

Binds to 127.0.0.1 only: transcripts can contain anything you typed or read.
"""
import argparse, glob, json, os, re, subprocess, threading, time, urllib.request
from collections import deque
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
CLAUDE = os.path.expanduser(os.environ.get("CLAUDE_CONFIG_DIR", "~/.claude"))
KEEP_S = 8 * 86400        # ignore transcripts untouched for longer than this
MAX_GAP_S = 15 * 60       # a silence longer than this inside a turn is not counted as work
QUIET_S = 5 * 60          # a busy agent silent for this long is flagged
CLASH_S = 60 * 60         # two open sessions editing one file within this window
SETTLE_S = 20             # a subagent that ended its turn this long ago is finished
MAX_REPLY_S = 2 * 3600    # longer waits are treated as you being away, not as a reply time

ASK_TOOLS = {"AskUserQuestion", "ExitPlanMode"}
EDIT_TOOLS = {"Edit", "Write", "NotebookEdit", "MultiEdit"}


def ts(s):
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError, TypeError):
        return None


def clip(s, n=160):
    s = re.sub(r"\s+", " ", str(s or "")).strip()
    return s if len(s) <= n else s[: n - 1] + "…"


def describe(name, inp):
    """One readable line for a tool call."""
    inp = inp if isinstance(inp, dict) else {}
    base = os.path.basename(str(inp.get("file_path") or inp.get("notebook_path") or ""))
    if name == "Bash":
        return clip(inp.get("description") or inp.get("command") or "Running a command")
    if name == "Read":
        return f"Reading {base}"
    if name in EDIT_TOOLS:
        return f"{'Writing' if name == 'Write' else 'Editing'} {base}"
    if name in ("Agent", "Task"):
        return clip(f"Started subagent: {inp.get('description', '')}")
    if name in ("Grep", "Glob"):
        return clip(f"Searching for {inp.get('pattern', '')}")
    if name == "WebSearch":
        return clip(f"Searching the web: {inp.get('query', '')}")
    if name == "WebFetch":
        return clip(f"Fetching {inp.get('url', '')}")
    if name == "Skill":
        return clip(f"Loading skill {inp.get('skill', '')}")
    if name == "AskUserQuestion":
        q = (inp.get("questions") or [{}])[0]
        return clip("Asking you: " + str(q.get("question", "") if isinstance(q, dict) else ""))
    if name == "ExitPlanMode":
        return "Waiting for you to approve a plan"
    if name.startswith("mcp__"):
        parts = name.split("__")
        server = parts[1] if len(parts) > 1 else ""
        server = "" if re.fullmatch(r"[0-9a-f-]{36}", server) else server.replace("_", " ") + ": "
        tool = re.sub(r"(?<=[a-z])(?=[A-Z])", " ", parts[-1]).replace("_", " ").strip().lower()
        return clip(server + tool)
    return name


class Transcript:
    """Incrementally parsed JSONL transcript. Only appended bytes are re-read."""

    def __init__(self, path):
        self.path = path
        self.id = os.path.basename(path)[:-6]
        self.is_sub = "/subagents/" in path
        self.reset()

    def reset(self):
        self.off = 0
        self.first = self.last = None
        self.title = self.auto_title = ""
        self.prompt = self.first_prompt = ""
        self.model = self.branch = self.cwd = ""
        self.ended = False            # last thing that happened was the end of a turn
        self.ended_at = None
        self.usage = {}               # message id -> (time, output, fresh input)
        self.work = []                # [start, end] seconds actually working
        self.pending = {}             # tool id -> (name, text, time)
        self.owned = set()            # tool ids this transcript issued
        self.results = {}             # tool id -> time
        self.edits = {}               # file -> last edit time
        self.log = deque(maxlen=60)
        self.said = ""
        self.tools = 0
        self.errors = 0
        self.replies = []             # (time, seconds you took)
        self.issues = set()
        self.pr = ""

    def poll(self):
        size = os.path.getsize(self.path)
        if size < self.off:
            self.reset()
        if size == self.off:
            return
        with open(self.path, "rb") as f:
            f.seek(self.off)
            data = f.read()
        end = data.rfind(b"\n") + 1   # keep a half-written last line for next time
        self.off += end
        for line in data[:end].splitlines():
            if line.startswith(b'{"type":"api-request'):
                continue              # large raw request copies, nothing we need
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if isinstance(row, dict):
                self.feed(row)

    def feed(self, r):
        kind = r.get("type")
        if kind == "custom-title":
            self.title = r.get("customTitle") or self.title
        elif kind == "ai-title":
            self.auto_title = r.get("aiTitle") or self.auto_title
        elif kind == "pr-link":
            self.pr = r.get("prUrl") or self.pr
        if kind not in ("user", "assistant", "system", "attachment"):
            return
        t = ts(r.get("timestamp"))
        if t is None:
            return
        self.cwd = r.get("cwd") or self.cwd
        self.branch = r.get("gitBranch") or self.branch
        msg = r.get("message") if isinstance(r.get("message"), dict) else {}
        content = msg.get("content")
        blocks = [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []

        is_result = any(b.get("type") == "tool_result" for b in blocks)
        human = kind == "user" and not is_result and not r.get("isMeta")
        if kind in ("system", "attachment") and self.ended:
            return                    # housekeeping between turns is not work

        if self.ended and self.ended_at and human:
            wait = t - self.ended_at
            if 0 < wait <= MAX_REPLY_S and (r.get("origin") or {}).get("kind") == "human":
                self.replies.append((t, wait))
        elif not self.ended and self.last and 0 <= t - self.last <= MAX_GAP_S:
            if self.work and self.last - self.work[-1][1] < 1:
                self.work[-1][1] = max(self.work[-1][1], t)
            else:
                self.work.append([self.last, t])
        self.first = min(self.first or t, t)
        self.last = max(self.last or t, t)

        if kind == "user":
            self.ended = False
            for b in blocks:
                if b.get("type") == "tool_result":
                    tid = b.get("tool_use_id")
                    self.pending.pop(tid, None)
                    self.results[tid] = t
                    if b.get("is_error"):
                        self.errors += 1
                        self.log.append((t, "error", clip(self._text(b.get("content")), 220)))
            if human:
                text = content if isinstance(content, str) else " ".join(
                    b.get("text", "") for b in blocks if b.get("type") == "text")
                interrupted = "[Request interrupted" in text
                text = clip(re.sub(r"<([\w-]+)[^>]*>.*?</\1>", " ", text, flags=re.S), 600)
                if interrupted:
                    self.ended, self.ended_at = True, t
                    self.pending.clear()
                elif text:
                    self.prompt = text
                    self.first_prompt = self.first_prompt or text
                    self.issues |= set(re.findall(r"\b[A-Z][A-Z0-9]{1,6}-\d+\b", text))
                    self.log.append((t, "task" if self.is_sub else "you", clip(text, 220)))
        elif kind == "assistant":
            self.ended = False
            if msg.get("model") and msg["model"] != "<synthetic>":
                self.model = msg["model"]
            u = msg.get("usage") or {}
            if msg.get("id"):         # one message spans several rows, each repeating usage
                old = self.usage.get(msg["id"], (t, 0, 0))
                fresh = (u.get("input_tokens") or 0) + (u.get("cache_creation_input_tokens") or 0)
                self.usage[msg["id"]] = (old[0], max(old[1], u.get("output_tokens") or 0), max(old[2], fresh))
            for b in blocks:
                if b.get("type") == "tool_use":
                    name, inp = b.get("name", ""), b.get("input") or {}
                    self.tools += 1
                    text = describe(name, inp)
                    self.pending[b.get("id")] = (name, text, t)
                    self.owned.add(b.get("id"))
                    self.log.append((t, "tool", text))
                    if name in EDIT_TOOLS and isinstance(inp, dict):
                        path = inp.get("file_path") or inp.get("notebook_path")
                        if path:
                            self.edits[path] = t
                elif b.get("type") == "text" and b.get("text", "").strip():
                    self.said = clip(b["text"], 600)
                    self.log.append((t, "said", clip(b["text"], 220)))
            if msg.get("stop_reason") in ("end_turn", "stop_sequence", "refusal") or r.get("isApiErrorMessage"):
                self.ended, self.ended_at = True, t
                self.pending.clear()

    @staticmethod
    def _text(c):
        if isinstance(c, list):
            return " ".join(b.get("text", "") for b in c if isinstance(b, dict))
        return c or ""

    def spans(self, since, now, active):
        out = [[max(a, since), b] for a, b in self.work if b > since]
        if active and self.last and now - self.last <= MAX_GAP_S:
            if out and self.last - out[-1][1] < 1:
                out[-1][1] = now
            else:
                out.append([max(self.last, since), now])
        merged = []
        for a, b in out:              # joins gaps too small to see
            if merged and a - merged[-1][1] < 15:
                merged[-1][1] = b
            else:
                merged.append([a, b])
        return merged


class Linear:
    """Open Linear issues, live with a key or from the saved snapshot without one."""
    QUERY = """query($after:String){issues(first:100,after:$after,filter:{state:{type:{nin:["completed","canceled"]}}}){
      nodes{identifier title url priority state{name type} project{name} branchName updatedAt}
      pageInfo{hasNextPage endCursor}}}"""

    def __init__(self):
        self.data = {"mode": "none", "issues": [], "asOf": None, "error": None}
        self.snapshot()

    def snapshot(self):
        try:
            with open(os.path.join(HERE, "linear.local.json")) as f:
                d = json.load(f)
            self.data = {"mode": "snapshot", "issues": d["issues"], "asOf": d["asOf"], "error": None}
        except (OSError, ValueError, KeyError):
            pass

    @staticmethod
    def key():
        if os.environ.get("LINEAR_API_KEY"):
            return os.environ["LINEAR_API_KEY"]
        try:
            p = subprocess.run(["security", "find-generic-password", "-s", "agent-dashboard-linear", "-w"],
                               capture_output=True, text=True, timeout=30)
            return p.stdout.strip() if p.returncode == 0 else ""
        except (OSError, subprocess.TimeoutExpired):
            return ""

    def fetch(self, key):
        issues, after = [], None
        while True:
            req = urllib.request.Request(
                "https://api.linear.app/graphql",
                json.dumps({"query": self.QUERY, "variables": {"after": after}}).encode(),
                {"Content-Type": "application/json", "Authorization": key})
            with urllib.request.urlopen(req, timeout=20) as r:
                body = json.load(r)
            if body.get("errors"):
                raise RuntimeError(body["errors"][0].get("message", "Linear rejected the query"))
            page = body["data"]["issues"]
            for n in page["nodes"]:
                issues.append({"id": n["identifier"], "title": n["title"], "url": n["url"],
                               "priority": n["priority"], "state": n["state"]["name"],
                               "stateType": n["state"]["type"], "branch": n.get("branchName") or "",
                               "project": (n.get("project") or {}).get("name", "")})
            if not page["pageInfo"]["hasNextPage"]:
                return issues
            after = page["pageInfo"]["endCursor"]

    def loop(self):
        while True:
            key = self.key()
            if key:
                try:
                    self.data = {"mode": "live", "issues": self.fetch(key), "asOf": time.time(), "error": None}
                except Exception as e:  # keep showing the last good list, with the reason
                    self.data = {**self.data, "error": clip(e, 200)}
            time.sleep(60)


class Board:
    def __init__(self):
        self.lock = threading.Lock()
        self.files = {}
        self.metas = {}
        self.linear = Linear()

    def scan(self, now):
        for p in glob.glob(os.path.join(CLAUDE, "projects", "**", "*.jsonl"), recursive=True):
            try:
                if p not in self.files:
                    name = os.path.basename(p)
                    if "/subagents/" in p and not name.startswith("agent-"):
                        continue      # workflow journals
                    if now - os.path.getmtime(p) > KEEP_S:
                        continue
                    self.files[p] = Transcript(p)
                self.files[p].poll()
            except OSError:
                self.files.pop(p, None)

    def live(self):
        out = {}
        for p in glob.glob(os.path.join(CLAUDE, "sessions", "*.json")):
            try:
                with open(p) as f:
                    d = json.load(f)
                os.kill(int(d["pid"]), 0)
            except (OSError, ValueError, KeyError, TypeError):
                continue
            out[d.get("sessionId")] = d
        return out

    def meta(self, t):
        cached = self.metas.get(t.path)
        if cached and cached.get("finished"):
            return cached
        try:
            with open(t.path[:-6] + ".meta.json") as f:
                self.metas[t.path] = json.load(f)
        except (OSError, ValueError):
            pass
        return self.metas.get(t.path, {})

    @staticmethod
    def common(t, now, since, state):
        pend = list(t.pending.values())
        ask = next((p for p in pend if p[0] in ASK_TOOLS), None)
        cur = ask or (pend[-1] if pend else None)
        active = state == "working"
        return {
            "id": t.id, "state": state, "model": t.model, "branch": t.branch,
            "project": os.path.basename(t.cwd.rstrip("/")) if t.cwd else "",
            "first": t.first, "last": t.last,
            "current": (cur[1] if cur else "Thinking") if active or state == "needs" else "",
            "currentSince": cur[2] if cur else t.last,
            "spans": t.spans(since, now, active),
            "output": sum(u[1] for u in t.usage.values() if u[0] >= since),
            "fresh": sum(u[2] for u in t.usage.values() if u[0] >= since),
            "tools": t.tools, "errors": t.errors, "said": t.said,
            "files": [f for f, _ in sorted(t.edits.items(), key=lambda x: -x[1])][:30],
            "log": [{"t": a, "k": b, "text": c} for a, b, c in reversed(t.log)],
        }

    def build(self, hours):
        with self.lock:
            now = time.time()
            since = now - hours * 3600
            self.scan(now)
            live = self.live()
            mains = {t.id: t for t in self.files.values() if not t.is_sub}
            subs = {}
            for t in self.files.values():
                if t.is_sub:
                    subs.setdefault(t.path.split("/subagents/")[0].split("/")[-1], []).append(t)

            sessions, alerts, replies = [], [], []
            for sid, t in mains.items():
                info = live.get(sid)
                if not t.first or (not info and t.last < since):
                    continue
                asking = next((p for p in t.pending.values() if p[0] in ASK_TOOLS), None)
                if not info:
                    state = "closed"
                elif asking or info.get("status") not in ("busy", "idle", None):
                    state = "needs"
                elif info.get("status") == "busy" or (info.get("status") is None and not t.ended):
                    state = "working"
                else:
                    state = "ready"
                s = self.common(t, now, since, state)
                host = (info or {}).get("hostSessionId")
                s.update(title=(info or {}).get("name") or t.title or t.auto_title or clip(t.first_prompt, 60) or "Untitled",
                         prompt=t.prompt, issues=sorted(t.issues | set(re.findall(r"[A-Z][A-Z0-9]{1,6}-\d+", t.branch.upper()))),
                         pr=t.pr, link=f"claude://claude.ai/epitaxy/{host}" if host else "", subs=[])
                replies += [w for at, w in t.replies if at >= since]

                family = subs.get(sid, [])
                owner = {tid: x.id for x in [t, *family] for tid in x.owned}
                results = {k: v for x in [t, *family] for k, v in x.results.items()}
                for a in sorted(family, key=lambda x: x.first or 0):
                    if not a.first:
                        continue
                    m = self.meta(a)
                    tid = m.get("toolUseId")
                    settled = a.ended and now - a.last > SETTLE_S
                    done = m.get("finished") or settled or (
                        m.get("requestShape") == "foreground" and tid in results)
                    st = "done" if done else "working" if info else "closed"
                    if st != "working" and a.last < since:
                        continue
                    c = self.common(a, now, since, st)
                    parent = owner.get(tid)
                    c.update(title=m.get("description") or clip(a.first_prompt, 60) or a.id,
                             kind=m.get("agentType", ""), prompt=a.first_prompt,
                             model=a.model or m.get("model", ""),
                             parent=parent if parent and parent != sid else None)
                    s["subs"].append(c)
                sessions.append(s)

                # Waiting on a subagent is not going quiet: only the silent subagent itself is flagged.
                waited_on = {c["parent"] or sid for c in s["subs"] if c["state"] == "working"}
                if state == "needs":
                    alerts.append({"kind": "needs", "id": sid, "since": s["currentSince"], "title": s["title"],
                                   "text": asking[1] if asking else "Waiting for your approval: " + s["current"]})
                elif state == "ready":
                    alerts.append({"kind": "ready", "id": sid, "since": t.ended_at or t.last, "title": s["title"],
                                   "text": clip(t.said, 180) or "Finished its turn"})
                elif state == "working" and now - t.last > QUIET_S and sid not in waited_on:
                    alerts.append({"kind": "quiet", "id": sid, "since": t.last, "title": s["title"],
                                   "text": f"No activity recorded. Last step: {s['current']}"})
                for c in s["subs"]:
                    if c["state"] == "working" and now - c["last"] > QUIET_S and c["id"] not in waited_on:
                        alerts.append({"kind": "quiet", "id": c["id"], "since": c["last"], "title": c["title"],
                                       "text": f"Subagent has gone quiet. Last step: {c['current']}"})

            touched = {}
            for s in sessions:
                if s["state"] == "closed":
                    continue
                for x in [mains[s["id"]], *subs.get(s["id"], [])]:
                    for f, at in x.edits.items():
                        if now - at < CLASH_S:
                            touched.setdefault(f, {})[s["id"]] = (s["title"], at)
            for f, who in touched.items():
                if len(who) > 1:
                    alerts.append({"kind": "clash", "id": next(iter(who)), "since": max(a for _, a in who.values()),
                                   "title": os.path.basename(f),
                                   "text": "Edited in the last hour by " + " and ".join(n for n, _ in who.values())})
            rank = {"needs": 0, "clash": 1, "quiet": 2, "ready": 3}
            alerts.sort(key=lambda a: (rank[a["kind"]], a["since"]))
            order = {"needs": 0, "working": 1, "ready": 2, "closed": 3}
            sessions.sort(key=lambda s: (order[s["state"]], -s["last"]))
            replies.sort()
            return {"now": now, "since": since, "hours": hours, "sessions": sessions, "alerts": alerts,
                    "replyMedian": replies[len(replies) // 2] if replies else None, "replyCount": len(replies),
                    "linear": self.linear.data}


BOARD = Board()


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        # Refuse other hostnames so a web page cannot reach this through DNS rebinding.
        if self.headers.get("Host", "").rsplit(":", 1)[0] not in ("localhost", "127.0.0.1"):
            return self.reply(403, b"Forbidden", "text/plain")
        path, _, query = self.path.partition("?")
        if path == "/":
            with open(os.path.join(HERE, "index.html"), "rb") as f:
                return self.reply(200, f.read(), "text/html; charset=utf-8")
        if path == "/api/state":
            m = re.search(r"hours=(\d+)", query)
            hours = min(168, max(1, int(m.group(1)))) if m else 6
            return self.reply(200, json.dumps(BOARD.build(hours)).encode(), "application/json")
        self.reply(404, b"Not found", "text/plain")

    def reply(self, code, body, kind):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description="Live dashboard of Claude Code agents")
    ap.add_argument("--port", type=int, default=8790)
    args = ap.parse_args()
    threading.Thread(target=BOARD.linear.loop, daemon=True).start()
    print(f"Agent dashboard: http://localhost:{args.port}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()
