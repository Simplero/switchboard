#!/usr/bin/env python3
"""switchboard-serve: the Switchboard node. The Switchboard iPhone app's way in on this machine,
also when your Mac is closed, asleep or offline.

Switchboard on the Mac installs this file here (a systemd user service on Linux, a launchd agent
on a Mac) with switchboard-rules.json and its settings (serve.json: the Simplero sign-in, the
owner, this machine's name). It speaks the same WebSocket protocol as Switchboard on a Mac
(SBRemote.swift) and reports itself to Simplero like a Mac, so the phone lists this machine with
your Macs and talks to it directly. It shows the sessions that run here in tmux (switchboard-remote:
Claude, Codex, Grok, Antigravity): their state (the rules of SBScreen), their conversation (as
SBConversation reads it), a summary from Haiku on this machine's own Claude logins (the prompt of
SBBackground), and their terminal. You can answer, press keys, send files, start, close and resume
sessions, and search them. When a session waits for you, it tells Simplero (a phone alert).

The Mac's Switchboard writes rows.json here every 30 s: its rows for these sessions (names, Board
column, pins, its summaries). This node uses them for names and, while they are fresh (the Mac is
up), for summaries, so Haiku reads each screen once. The Mac also sends the phone alerts while it
is up and signed in, for the sessions it shows; this node sends the rest. A phone from before the
node (it does not say "merge" in hello) gets only the sessions the Mac does not list while the Mac
is up, so no session shows twice; a newer phone merges both and talks to this node for them.
The phone's Close, Done and Park end the agent here and go to the Mac too (ops.json): the Mac
closes the session's tabs there (Done also moves it to the Archive) and answers in ops-ack.json.

Who gets in: only devices of this machine's own Tailscale login (`tailscale whois`), and then
only the Simplero login that owns the Mac's Switchboard (serve.json, written by the Mac).

    switchboard-serve [serve.json]      run (the service does this)
    switchboard-serve version
"""
import asyncio
import base64
import concurrent.futures
import glob
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid

VERSION = 2
HOME = os.path.expanduser("~")
IS_MAC = sys.platform == "darwin"
STATE = HOME + "/.cache/switchboard"
# switchboard-remote keeps its files here (run-<id>.sh, alias-<id>), whatever this node's state folder is.
HELPER_STATE = HOME + "/.cache/switchboard"
CONF_PATH = os.environ.get("SWITCHBOARD_SERVE_CONF") or (sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] != "version" else HOME + "/.config/switchboard/serve.json")
KINDS = ["claude", "codex", "grok", "agy"]
AGENT_NAMES = {"claude": "Claude", "codex": "Codex", "grok": "Grok", "agy": "Antigravity"}
UUID_RE = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")


def log(*a):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), *a, flush=True)


# MARK: Settings (written by the Mac)

_conf = {"mtime": -1, "c": {}}


def conf():
    try:
        m = os.path.getmtime(CONF_PATH)
    except OSError:
        return _conf["c"]
    if m != _conf["mtime"]:
        try:
            with open(CONF_PATH) as f:
                _conf["c"] = json.load(f)
            _conf["mtime"] = m
        except (OSError, ValueError) as e:
            log("serve.json:", e)
    return _conf["c"]


def name_here():
    return conf().get("name") or os.uname().nodename.split(".")[0]


def tmux_name():
    return conf().get("tmux") or "switchboard"


def state_dir():
    return conf().get("state") or STATE


def read_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def write_json(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f)
    os.replace(tmp, path)


def tilde(p):
    if p == HOME:
        return "~"
    return "~" + p[len(HOME):] if p and p.startswith(HOME + "/") else p


def expand(p):
    return HOME + p[1:] if p and p.startswith("~") else p


def run(args, input=None, timeout=10, env=None):
    try:
        r = subprocess.run(args, input=input, capture_output=True, timeout=timeout, env=env)
        return r.returncode, r.stdout.decode("utf-8", "replace")
    except (OSError, subprocess.TimeoutExpired):
        return -1, ""


def tmux(*args, input=None):
    return run(["tmux", "-u", "-L", tmux_name()] + list(args), input=input)


def helper_env(agent=None, name=None):
    env = dict(os.environ)
    c = conf()
    if c.get("claude"):
        env["SWITCHBOARD_CLAUDE_BIN"] = c["claude"]
    if c.get("tmux"):
        env["SWITCHBOARD_TMUX"] = c["tmux"]
    if c.get("agents"):
        env["SWITCHBOARD_AGENT_BIN"] = expand(c["agents"])
    if c.get("agent_home"):
        env["SWITCHBOARD_AGENT_HOME"] = expand(c["agent_home"])
    env.setdefault("LANG", "C.UTF-8")
    if agent and agent != "claude":
        env["SB_AGENT"] = agent
    else:
        env.pop("SB_AGENT", None)
    if name:
        env["SB_NAME"] = name
    return env


def helper(*args, timeout=30, agent=None, name=None):
    try:
        r = subprocess.run([HOME + "/.local/bin/switchboard-remote"] + list(args), capture_output=True, timeout=timeout,
                           env=helper_env(agent, name))
        return r.returncode, r.stdout.decode("utf-8", "replace")
    except (OSError, subprocess.TimeoutExpired) as e:
        return -1, str(e)


def agent_home():
    return expand(conf().get("agent_home") or "~")


# MARK: The rules (switchboard-rules.json, shared with SBScreen.swift and SBBackground.swift)

def rules_path():
    c = conf()
    if c.get("rules"):
        return expand(c["rules"])
    here = os.path.dirname(os.path.realpath(__file__))
    for p in [here + "/switchboard-rules.json", HOME + "/.local/share/switchboard/rules.json"]:
        if os.path.exists(p):
            return p
    return HOME + "/.local/share/switchboard/rules.json"


class Rules:
    def __init__(self, path):
        j = read_json(path, None)
        if not isinstance(j, dict) or "screen" not in j:
            raise SystemExit(f"switchboard-rules.json is missing or broken ({path})")
        for name, r in j["screen"].items():
            flags = re.M | (re.I if "i" in (r.get("flags") or "") else 0)
            setattr(self, name, re.compile(r["re"], flags))
        self.prompt = j.get("summary_prompt") or ""


R = None


def lines(s):
    return s.splitlines()


def conversation_part(screen):
    """The screen without the agent's input box and status lines below it (SBScreen.conversationPart)."""
    ls = lines(screen)
    rules = [i for i, l in enumerate(ls) if R.rule.search(l)]
    tail = [i for i in rules if i >= len(ls) - 25]
    if len(tail) >= 2:
        ls = ls[:tail[-2]]
    elif tail:
        ls = ls[:tail[-1]]
    return "\n".join(l.rstrip() for l in ls if l.strip() and not R.footer.search(l))


def clean_tail(screen, n=70):
    ls = [l for l in (x.rstrip() for x in lines(screen)) if not R.noise.search(l)]
    return "\n".join(ls[-n:]).strip()


def last_lines(screen, n=15):
    return [l for l in lines(screen) if l.strip()][-n:]


def hit_limit(screen):
    last = "\n".join(last_lines(screen)).lower()
    return "hit your limit" in last or "usage limit reached" in last or "limit reached ∙" in last or "limit reached ·" in last


def login_failed(screen):
    return any(R.loginError.search(l) for l in last_lines(screen))


def screen_state(screen):
    """"permission", "working" or "idle" (SBScreen.state)."""
    last = [l for l in lines(screen) if l.strip()][-25:]
    if R.permission.search("\n".join(last)):
        return "permission"
    for l in last[-12:]:
        if R.spinner.search(l) or R.codexWorking.search(l) or R.agyWorking.search(l) or R.piWorking.search(l):
            return "working"
    return "idle"


def pi_line(l):
    """Pi's working line without its rule and spinner; nothing for a plain "Working" (SBScreen.piLine)."""
    t = l.strip("─ ").strip()
    if t and 0x2801 <= ord(t[0]) <= 0x28FF:
        t = t[1:].strip()
    return "" if t == "Working" else t


def working_line(screen):
    for l in reversed([l for l in lines(screen) if l.strip()]):
        if R.spinner.search(l) or R.codexWorking.search(l) or R.brailleSpinner.search(l) or R.piWorking.search(l):
            return pi_line(l) if R.piWorking.search(l) else l.strip()
    return ""


def summary_key(screen):
    text = "\n".join(lines(conversation_part(screen))[-40:])
    return hashlib.sha1(text.encode("utf-8")).hexdigest()


def waits_for(screen):
    """What a permission question waits for (SBAlerts.waitsFor)."""
    ls = [l.strip("│ \t") for l in lines(screen)]
    q = max((i for i, l in enumerate(ls) if l.startswith("Do you want to")), default=None)
    if q is None:
        return None
    h = max((i for i, l in enumerate(ls[:q]) if l == "Bash command"), default=None)
    if h is not None:
        cmd = next((l for l in ls[h + 1:q] if l), None)
        if cmd:
            return "Waits to run: " + cmd[:120]
    return None if ls[q].startswith("Do you want to proceed") else ls[q][:140]


# MARK: Conversations (SBConversation.swift)

def iso_time(s):
    try:
        from datetime import datetime
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except (ValueError, AttributeError, TypeError):
        return 0


def between(s, a, b):
    i = s.find(a)
    if i < 0:
        return None
    j = s.find(b, i + len(a))
    return s[i + len(a):j].strip() if j >= 0 else None


def typed(raw):
    t = raw
    if "<command-name>" in t:
        name = between(t, "<command-name>", "</command-name>") or ""
        args = between(t, "<command-args>", "</command-args>") or ""
        line = (name if name.startswith("/") else "/" + name) + (" " + args if args else "")
        return None if line == "/" else (line, False)
    for skip in ["<local-command-stdout>", "<local-command-stderr>", "<task-notification>", "<bash-stdout>", "<bash-stderr>", "Caveat: "]:
        if t.startswith(skip):
            return None
    if t.startswith("<bash-input>"):
        cmd = between(t, "<bash-input>", "</bash-input>")
        if cmd is not None:
            return ("! " + cmd, False)
    t = re.sub(r"<system-reminder>.*?</system-reminder>", "", t, flags=re.S).strip()
    if not t:
        return None
    if t in ("[Request interrupted by user]", "[Request interrupted by user for tool use]"):
        return ("Stopped", True)
    return (t, False)


SKIPPED_PROMPTS = ["<environment_context>", "<system-reminder>", "<user_info>", "<permissions instructions>", "# AGENTS.md instructions",
                   "<local-command-stdout>", "<local-command-stderr>", "<command-name>", "<command-message>", "Caveat: The messages below"]


def is_prompt(s):
    t = s.strip()
    return bool(t) and not any(t.startswith(p) for p in SKIPPED_PROMPTS)


def text_content(v):
    if isinstance(v, str):
        return v
    if not isinstance(v, list):
        return None
    texts = []
    for i in v:
        if not isinstance(i, dict) or i.get("type") not in (None, "text", "input_text", "output_text"):
            continue
        t = i.get("text") if isinstance(i.get("text"), str) else i.get("content")
        if isinstance(t, str):
            texts.append(t)
    return "\n".join(texts) if texts else None


def result_text(c):
    s = ""
    if isinstance(c, str):
        s = c
    elif isinstance(c, list):
        s = "\n".join(p.get("text", "") if p.get("type") == "text" else "[Image]" for p in c if isinstance(p, dict) and p.get("type") in ("text", "image"))
    s = s.strip()
    return s[:1500] + "\n…" if len(s) > 1500 else s


def one_line(x, n=240):
    if not isinstance(x, str):
        return None
    t = (x.splitlines() or [x])[0].strip()
    if not t:
        return None
    return t[:n] + "…" if len(t) > n else t


def tool_name(name):
    if not name.startswith("mcp__"):
        return name
    parts = [p for p in name.split("_") if p]
    return parts[-1] if parts else name


def detail(name, inp):
    def s(k):
        v = inp.get(k)
        return v if isinstance(v, str) and v else None

    short = one_line
    if name == "Bash":
        return short(s("command"))
    if name in ("Read", "Write", "Edit", "MultiEdit"):
        return tilde(s("file_path")) if s("file_path") else None
    if name == "NotebookEdit":
        return tilde(s("notebook_path")) if s("notebook_path") else None
    if name == "Grep":
        return short("  in ".join(x for x in [s("pattern"), tilde(s("path")) if s("path") else None] if x))
    if name == "Glob":
        return short(s("pattern"))
    if name == "WebFetch":
        return short(s("url"))
    if name == "WebSearch":
        return short(s("query"))
    if name in ("Task", "Agent"):
        return short(s("description") or s("prompt"))
    if name == "Skill":
        return short(s("skill"))
    if name == "ToolSearch":
        return short(s("query"))
    if name == "TodoWrite":
        return f"{len(inp['todos'])} to-dos" if isinstance(inp.get("todos"), list) else None
    if name == "AskUserQuestion":
        qs = inp.get("questions")
        return short(qs[0].get("question")) if isinstance(qs, list) and qs and isinstance(qs[0], dict) else None
    for k in ["query", "title", "url", "path", "id", "name", "description"]:
        if s(k):
            return short(s(k))
    for v in inp.values():
        if isinstance(v, str):
            return short(v)
    return None


def decoded(s):
    try:
        return json.loads(s)
    except (ValueError, TypeError):
        return None


def no_scheme(p):
    return p[7:] if p.startswith("file://") else p


def unwrap_tag(s, tag):
    t = s.strip()
    if not t.startswith("<" + tag) or ">" not in t:
        return t
    t = t[t.index(">") + 1:]
    end = t.rfind("</" + tag + ">")
    if end >= 0:
        t = t[:end]
    return t.strip()


def grok_tool(name, a):
    def s(k):
        v = a.get(k)
        return v if isinstance(v, str) and v else None

    if name == "run_terminal_command":
        return "Bash", one_line(s("command"))
    if name == "read_file":
        return "Read", tilde(s("target_file")) if s("target_file") else None
    if name == "write":
        return "Write", tilde(s("file_path")) if s("file_path") else None
    if name == "search_replace":
        return "Edit", tilde(s("file_path")) if s("file_path") else None
    if name == "grep":
        return "Grep", one_line("  in ".join(x for x in [s("pattern"), tilde(s("path")) if s("path") else None] if x))
    if name == "list_dir":
        return "List", tilde(s("target_directory")) if s("target_directory") else None
    if name == "web_fetch":
        return "WebFetch", one_line(s("url"))
    if name == "web_search":
        return "WebSearch", one_line(s("query"))
    if name == "todo_write":
        return "TodoWrite", f"{len(a['todos'])} to-dos" if isinstance(a.get("todos"), list) else None
    if name == "ask_user_question":
        qs = a.get("questions")
        return "AskUserQuestion", one_line(qs[0].get("question")) if isinstance(qs, list) and qs and isinstance(qs[0], dict) else None
    if name == "use_tool":
        tn = s("tool_name") or "use_tool"
        return (tn.split("__")[-1] or tn), detail("", a.get("tool_input") if isinstance(a.get("tool_input"), dict) else {})
    return name, detail("", a)


def agy_tool(name, raw):
    a = {k: (decoded(v) if isinstance(v, str) and decoded(v) is not None else v) for k, v in raw.items()}

    def s(k):
        v = a.get(k)
        return v if isinstance(v, str) and v else None

    if name == "run_command":
        return "Bash", one_line(s("CommandLine"))
    if name == "read_file":
        return "Read", tilde(s("Path")) if s("Path") else None
    if name == "write_file":
        return "Write", tilde(s("Path")) if s("Path") else None
    if name == "edit_file":
        return "Edit", tilde(s("Path")) if s("Path") else None
    if name == "search_web":
        return "WebSearch", one_line(s("query"))
    if name == "invoke_subagent":
        return "Agent", one_line(s("Prompt") or s("TypeName"))
    return name, detail("", a)


def agy_result(content):
    failed = False
    ls = [l for l in content.split("\n") if not l.startswith("Created At: ") and not l.startswith("Completed At: ")]
    for l in ls[:4]:
        if l.startswith("Command exited with code "):
            code = l[len("Command exited with code "):].strip(". ")
            failed = code.lstrip("-").isdigit() and int(code) != 0
    shown = [l for n, l in enumerate(ls) if not (n < 6 and (l == "Command output:" or (not failed and l.startswith("Command exited with code "))))]
    return "\n".join(shown), failed


class Reader:
    """A conversation file: its end once, then what the agent appends (SBConversation.Reader)."""
    FIRST = 6_000_000
    KEEP = 400

    def __init__(self, path, kind="claude"):
        self.path = path
        self.kind = kind
        self.offset = 0
        self.partial = b""
        self.items = []
        self.index = {}
        self.codex_items = False
        self.agy_pending = []

    def start(self):
        size = self.size()
        self.offset = size - self.FIRST if size > self.FIRST else 0
        self.read_new(self.offset > 0)
        return self.items

    def poll(self):
        size = self.size()
        if size < self.offset:
            self.items, self.index, self.partial = [], {}, b""
            return self.start()
        if size == self.offset:
            return []
        return self.read_new(False)

    def size(self):
        try:
            return os.path.getsize(self.path)
        except OSError:
            return 0

    def put(self, item):
        if item["id"] in self.index:
            self.items[self.index[item["id"]]] = item
        else:
            self.index[item["id"]] = len(self.items)
            self.items.append(item)

    def get(self, i):
        return dict(self.items[self.index[i]]) if i in self.index else None

    def read_new(self, skip_first):
        try:
            with open(self.path, "rb") as f:
                f.seek(self.offset)
                data = f.read()
        except OSError:
            return []
        base = self.offset - len(self.partial)
        self.offset += len(data)
        buf = self.partial + data
        if self.kind == "codex" and not self.codex_items and b'"item_completed"' in buf:
            self.codex_items = True
        changed = []
        start = 0
        first = skip_first
        while True:
            nl = buf.find(b"\n", start)
            if nl < 0:
                break
            line, at = buf[start:nl], base + start
            start = nl + 1
            if first:
                first = False
                continue
            try:
                if self.kind == "codex":
                    changed.extend(self.parse_codex(line, at))
                elif self.kind == "grok":
                    changed.extend(self.parse_grok(line, at))
                elif self.kind == "agy":
                    changed.extend(self.parse_agy(line))
                else:
                    changed.extend(self.parse(line))
            except Exception as e:
                log("conversation line:", repr(e))
        self.partial = buf[start:]
        if len(self.items) > self.KEEP + 100:
            self.items = self.items[-self.KEEP:]
            self.index = {it["id"]: i for i, it in enumerate(self.items)}
        seen, out = set(), []
        for i in reversed(changed):
            if i not in seen:
                seen.add(i)
                out.append(i)
        return [self.items[self.index[i]] for i in reversed(out) if i in self.index]

    @staticmethod
    def item(id, role, text="", at=0):
        o = {"id": id, "r": role, "x": text, "at": int(at)}
        if role == "tool":
            o["te"] = False
            o["tok"] = False
        return o

    # Claude

    def parse(self, line):
        if not (line.startswith(b'{"parentUuid"') or line.startswith(b'{"type":"user"') or line.startswith(b'{"type":"assistant"')):
            return []
        try:
            j = json.loads(line)
        except ValueError:
            return []
        if j.get("isSidechain"):
            return []
        typ = j.get("type", "")
        uid = j.get("uuid") or str(uuid.uuid4())
        at = iso_time(j.get("timestamp", ""))
        content = (j.get("message") or {}).get("content")
        if typ == "user":
            return self.user(j, uid, at, content)
        if typ == "assistant":
            if not isinstance(content, list):
                return []
            out = []
            for n, b in enumerate(content):
                if not isinstance(b, dict):
                    continue
                if b.get("type") == "text":
                    text = (b.get("text") or "").strip()
                    if not text or text == "(no content)":
                        continue
                    i = f"{uid}#{n}"
                    self.put(self.item(i, "ai", text, at))
                    out.append(i)
                elif b.get("type") == "tool_use" and b.get("id"):
                    i = b["id"]
                    name = b.get("name") or "Tool"
                    it = self.get(i) or self.item(i, "tool", "", at)
                    it["tn"] = tool_name(name)
                    d = detail(name, b.get("input") or {})
                    if d:
                        it["td"] = d
                    self.put(it)
                    out.append(i)
            return out
        if typ == "system" and j.get("subtype") == "compact_boundary":
            self.put(self.item(uid, "note", "Conversation compacted", at))
            return [uid]
        return []

    def user(self, j, uid, at, content):
        if j.get("isCompactSummary") or j.get("isVisibleInTranscriptOnly"):
            return []
        if isinstance(content, str):
            if j.get("isMeta"):
                return []
            kind = (j.get("origin") or {}).get("kind")
            if kind and kind != "human":
                return []
            shown = typed(content)
            if not shown:
                return []
            self.put(self.item(uid, "note" if shown[1] else "you", shown[0], at))
            return [uid]
        if not isinstance(content, list):
            return []
        out, texts, images = [], [], 0
        for b in content:
            if not isinstance(b, dict):
                continue
            t = b.get("type")
            if t == "tool_result":
                i = b.get("tool_use_id")
                it = self.get(i)
                if not it:
                    continue
                it["tok"] = True
                it["te"] = bool(b.get("is_error"))
                it["to"] = result_text(b.get("content"))
                self.put(it)
                out.append(i)
            elif t == "text" and not j.get("isMeta"):
                shown = typed(b.get("text") or "")
                if shown and not shown[1]:
                    texts.append(shown[0])
            elif t == "image" and not j.get("isMeta"):
                images += 1
        if texts or images:
            text = "\n\n".join(texts)
            if images:
                mark = "[Image]" if images == 1 else f"[{images} images]"
                text = text + "\n" + mark if text else mark
            self.put(self.item(uid, "you", text, at))
            out.append(uid)
        return out

    # Codex

    def parse_codex(self, line, pos):
        if b'"event_msg"' not in line:
            return []
        try:
            j = json.loads(line)
        except ValueError:
            return []
        p = j.get("payload")
        if j.get("type") != "event_msg" or not isinstance(p, dict):
            return []
        at = iso_time(j.get("timestamp") or "")
        t = p.get("type")
        if t == "item_completed":
            it = p.get("item")
            if not isinstance(it, dict) or not it.get("type"):
                return []
            return self.codex_item(it, it["type"], it.get("id") or f"cx{pos}", at)
        if t == "turn_aborted":
            i = "cx-stop-" + (p.get("turn_id") or str(pos))
            self.put(self.item(i, "note", "Stopped", at))
            return [i]
        if t in ("user_message", "agent_message"):
            raw = p.get("message")
            if self.codex_items or not isinstance(raw, str):
                return []
            text = raw.strip()
            if not text:
                return []
            i = f"cx{pos}"
            if t == "user_message":
                shown = typed(text) if is_prompt(text) else None
                if not shown or shown[1]:
                    return []
                self.put(self.item(i, "you", shown[0], at))
            else:
                self.put(self.item(i, "ai", text, at))
            return [i]
        return []

    def codex_item(self, it, typ, i, at):
        def tool(name, d, output, failed):
            o = self.item(i, "tool", "", at)
            o["tn"] = name
            if d:
                o["td"] = d
            if output is not None:
                o["to"] = result_text(output)
            o["te"] = bool(failed)
            o["tok"] = True
            self.put(o)
            return [i]

        bad = it.get("status") in ("failed", "declined")
        if typ == "UserMessage":
            texts, images = [], 0
            for b in it.get("content") or []:
                if not isinstance(b, dict):
                    continue
                if isinstance(b.get("text"), str):
                    shown = typed(b["text"]) if is_prompt(b["text"]) else None
                    if shown and not shown[1]:
                        texts.append(shown[0])
                elif "image" in (b.get("type") or ""):
                    images += 1
            if not texts and not images:
                return []
            text = "\n\n".join(texts)
            if images:
                mark = "[Image]" if images == 1 else f"[{images} images]"
                text = text + "\n" + mark if text else mark
            self.put(self.item(i, "you", text, at))
            return [i]
        if typ == "AgentMessage":
            text = "\n\n".join(b.get("text") for b in it.get("content") or [] if isinstance(b, dict) and isinstance(b.get("text"), str)).strip()
            if not text:
                return []
            self.put(self.item(i, "ai", text, at))
            return [i]
        if typ == "CommandExecution":
            cmd = it.get("command") if isinstance(it.get("command"), list) else []
            shown = None
            for n, a in enumerate(cmd):
                if a in ("-lc", "-c") and n + 1 < len(cmd):
                    shown = cmd[n + 1]
                    break
            if shown is None:
                shown = " ".join(str(x) for x in cmd)
            code = it.get("exit_code") if isinstance(it.get("exit_code"), int) else 0
            return tool("Bash", one_line(shown), it.get("aggregated_output"), bad or code != 0)
        if typ == "McpToolCall":
            args = it.get("arguments") if isinstance(it.get("arguments"), dict) else {}
            result = it.get("result") if isinstance(it.get("result"), dict) else None
            output = result_text(result.get("content")) if result else None
            if output is None and it.get("error"):
                e = it["error"]
                output = e if isinstance(e, str) else (e.get("message") if isinstance(e, dict) else None)
            return tool(it.get("tool") or "Tool", detail("", args), output, bad or (result or {}).get("isError") is True)
        if typ == "Extension":
            if it.get("kind") != "web.search":
                return []
            return tool("WebSearch", one_line(it.get("query")), None, bad)
        if typ == "FileChange":
            paths = sorted(tilde(no_scheme(p)) for p in (it.get("changes") or {}).keys()) if isinstance(it.get("changes"), dict) else []
            d = (paths[0] + (f" and {len(paths) - 1} more" if len(paths) > 1 else "")) if paths else None
            out = "\n".join(x for x in [it.get("stdout"), it.get("stderr")] if isinstance(x, str) and x)
            return tool("Edit", d, out, bad)
        if typ == "ImageView":
            return tool("View image", tilde(no_scheme(it["path"])) if isinstance(it.get("path"), str) else None, None, bad)
        if typ == "ContextCompaction":
            self.put(self.item(i, "note", "Conversation compacted", at))
            return [i]
        return []

    # Grok

    def parse_grok(self, line, pos):
        try:
            j = json.loads(line)
        except ValueError:
            return []
        if not isinstance(j, dict):
            return []
        typ = j.get("type")
        i = f"g{pos}"
        if typ == "user":
            t = text_content(j.get("content"))
            if j.get("synthetic_reason") is not None or t is None:
                return []
            q = between(t, "<user_query>", "</user_query>")
            if q is not None:
                t = q
            elif not is_prompt(t):
                return []
            shown = typed(t)
            if not shown or shown[1]:
                return []
            self.put(self.item(i, "you", shown[0]))
            return [i]
        if typ == "assistant":
            out = []
            text = (text_content(j.get("content")) or "").strip()
            if text:
                self.put(self.item(i, "ai", text))
                out.append(i)
            for tc in j.get("tool_calls") or []:
                if not isinstance(tc, dict) or not tc.get("id"):
                    continue
                tid = tc["id"]
                args = decoded(tc.get("arguments")) if isinstance(tc.get("arguments"), str) else None
                it = self.get(tid) or self.item(tid, "tool")
                n, d = grok_tool(tc.get("name") or "Tool", args if isinstance(args, dict) else {})
                it["tn"] = n
                if d:
                    it["td"] = d
                self.put(it)
                out.append(tid)
            return out
        if typ == "tool_result":
            tid = j.get("tool_call_id")
            it = self.get(tid)
            if not it:
                return []
            text = text_content(j.get("content")) or ""
            if text.startswith("exit: "):
                first = text.split("\n", 1)[0]
                code = first[6:].strip()
                it["te"] = code.lstrip("-").isdigit() and int(code) != 0
                text = text[len(first):]
            it["to"] = result_text(unwrap_tag(text, "workspace_result"))
            it["tok"] = True
            self.put(it)
            return [tid]
        if typ == "backend_tool_call":
            kind = j.get("kind") if isinstance(j.get("kind"), dict) else {}
            if kind.get("tool_type") != "web_search" or not j.get("id"):
                return []
            it = self.item(j["id"], "tool")
            it["tn"] = "WebSearch"
            q = one_line((kind.get("action") or {}).get("query") if isinstance(kind.get("action"), dict) else None)
            if q:
                it["td"] = q
            it["tok"] = True
            self.put(it)
            return [j["id"]]
        return []

    # Antigravity

    def parse_agy(self, line):
        try:
            j = json.loads(line)
        except ValueError:
            return []
        if not isinstance(j, dict) or not j.get("type"):
            return []
        step = j.get("step_index")
        i = "a" + (str(step) if step is not None else str(uuid.uuid4()))
        at = iso_time(j.get("created_at") or "")
        content = j.get("content") if isinstance(j.get("content"), str) else ""
        typ = j["type"]
        if typ == "USER_INPUT":
            self.agy_pending = []
            t = between(content, "<USER_REQUEST>", "</USER_REQUEST>") or content
            shown = typed(t)
            if not shown or shown[1]:
                return []
            self.put(self.item(i, "you", shown[0], at))
            return [i]
        if typ == "PLANNER_RESPONSE":
            self.agy_pending = []
            out = []
            text = content.strip()
            if text:
                self.put(self.item(i, "ai", text, at))
                out.append(i)
            for n, tc in enumerate(j.get("tool_calls") or []):
                if not isinstance(tc, dict):
                    continue
                tid = f"{i}#{n}"
                it = self.item(tid, "tool", "", at)
                name, d = agy_tool(tc.get("name") or "Tool", tc.get("args") if isinstance(tc.get("args"), dict) else {})
                it["tn"] = name
                if d:
                    it["td"] = d
                self.put(it)
                self.agy_pending.append(tid)
                out.append(tid)
            return out
        if typ == "GENERIC":
            if not self.agy_pending:
                return []
            tid = self.agy_pending.pop(0)
            it = self.get(tid)
            if not it:
                return []
            text, failed = agy_result(content)
            it["tok"] = True
            if j.get("status") == "ERROR":
                it["te"] = True
                it["to"] = result_text(("Error: " + j["error"]) if isinstance(j.get("error"), str) else text)
            else:
                it["te"] = failed
                it["to"] = result_text(text)
            self.put(it)
            return [tid]
        if typ == "CHECKPOINT":
            self.put(self.item(i, "note", "Conversation compacted", at))
            return [i]
        return []


def project_dirs():
    dirs = conf().get("projects") or [".claude*/projects"]
    return [expand(d) if d.startswith("~") or d.startswith("/") else HOME + "/" + d for d in dirs]


_paths = {}


def safe_id(sid):
    return 8 <= len(sid) <= 80 and all(c.isascii() and (c.isalnum() or c in "-_") for c in sid)


def conversation_file(kind, sid):
    """The conversation's file here (SBConversation.localFile), cached; None while there is none."""
    if not safe_id(sid):
        return None
    hit = _paths.get((kind, sid))
    if hit and hit[0] and os.path.exists(hit[0]):
        return hit[0]
    if hit and time.time() - hit[1] < 10:
        return None
    home = agent_home()
    found = []
    if kind == "claude":
        for d in project_dirs():
            found.extend(glob.glob(d + "/*/" + sid + ".jsonl"))
    elif kind == "codex":
        found = glob.glob(home + f"/.codex/sessions/*/*/*/rollout-*-{sid}.jsonl") + glob.glob(home + f"/.codex/archived_sessions/rollout-*-{sid}.jsonl")
    elif kind == "grok":
        found = glob.glob(home + f"/.grok/sessions/*/{sid}/chat_history.jsonl")
    elif kind == "agy":
        # transcript_full.jsonl: the same steps, whole. transcript.jsonl cuts long ones in the middle.
        logs = home + f"/.gemini/antigravity-cli/brain/{sid}/.system_generated/logs/"
        found = [f for f in (logs + "transcript_full.jsonl", logs + "transcript.jsonl") if os.path.exists(f)][:1]
    path = max(found, key=lambda p: os.path.getmtime(p)) if found else None
    _paths[(kind, sid)] = (path, time.time())
    return path


def tail_bytes(path, n=400_000):
    try:
        with open(path, "rb") as f:
            size = os.path.getsize(path)
            f.seek(max(0, size - n))
            return f.read().decode("utf-8", "replace")
    except OSError:
        return ""


def transcript_facts(path):
    """Claude's transcript: the folder it works in last, its /rename name, its branch."""
    text = tail_bytes(path)
    out = {}
    for key, field in (("cwd", "cwd"), ("title", "customTitle"), ("branch", "gitBranch")):
        m = list(re.finditer(r'"%s":"((?:[^"\\]|\\.)*)"' % field, text))
        if m:
            try:
                out[key] = json.loads('"' + m[-1].group(1) + '"')
            except ValueError:
                pass
    return out


_titles = {"at": 0, "agy": {}, "codex": {}}


def agent_titles():
    """Antigravity's and Codex's own names for their conversations here (their /rename)."""
    if time.time() - _titles["at"] < 30:
        return _titles
    _titles["at"] = time.time()
    home = agent_home()
    db = home + "/.gemini/antigravity-cli/conversation_summaries.db"
    if os.path.exists(db):
        try:
            c = sqlite3.connect("file:%s?mode=ro" % db, uri=True, timeout=2)
            _titles["agy"] = {cid: " ".join(t.split()) for cid, t in c.execute(
                "select conversation_id, title from conversation_summaries where title != '' order by last_modified_time desc limit 300") if cid and t}
            c.close()
        except sqlite3.Error:
            pass
    idx = (os.environ.get("CODEX_HOME") or home + "/.codex") + "/session_index.jsonl"
    try:
        names = {}
        with open(idx) as f:
            for l in f:
                j = decoded(l)
                if isinstance(j, dict) and j.get("id") and j.get("thread_name"):
                    names[j["id"]] = j["thread_name"]
        _titles["codex"] = names
    except OSError:
        pass
    return _titles


# MARK: Summaries (Haiku on this machine's own Claude logins, SBBackground.summarize)

class Summaries:
    def __init__(self):
        self.lock = threading.Lock()
        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=2)
        self.cache = {}
        self.order = []
        self.wants = {}       # session key → the summary key it waits for now
        self.pending = set()
        self.failed = {}
        self.out = {}         # login → when it said "limit" or "not signed in"
        self.loaded = False
        self.dirty = False
        self.on_done = None

    def path(self):
        return state_dir() + "/node-summaries.json"

    def load(self):
        if self.loaded:
            return
        self.loaded = True
        j = read_json(self.path(), {})
        if isinstance(j, dict):
            self.order = [k for k in j.get("order") or [] if k in (j.get("s") or {})]
            self.cache = {k: (j.get("s") or {})[k] for k in self.order}

    def save(self):
        with self.lock:
            if not self.dirty:
                return
            self.dirty = False
            data = {"order": list(self.order), "s": dict(self.cache)}
        try:
            write_json(self.path(), data)
        except OSError:
            pass

    def get(self, key):
        self.load()
        with self.lock:
            return self.cache.get(key)

    def request(self, session, key, tail):
        """Ask Haiku about this screen, unless it is asked already or failed in the last minute."""
        self.load()
        if conf().get("summaries") is False:
            return
        with self.lock:
            self.wants[session] = key
            if key in self.pending or key in self.cache or time.time() - self.failed.get(key, 0) < 60:
                return
            self.pending.add(key)
        self.pool.submit(self.work, key, tail)

    def work(self, key, tail):
        with self.lock:
            # The screen changed while this waited: its summary is not wanted any more.
            if key not in self.wants.values():
                self.pending.discard(key)
                return
        s = self.summarize(tail)
        with self.lock:
            self.pending.discard(key)
            if s is None:
                self.failed[key] = time.time()
                return
            self.cache[key] = s
            self.order.append(key)
            if len(self.order) > 600:
                for k in self.order[:200]:
                    self.cache.pop(k, None)
                self.order = self.order[200:]
            self.dirty = True
        if self.on_done:
            self.on_done()

    def logins(self):
        c = conf()
        ds = [l.get("d") for l in c.get("logins") or [] if isinstance(l, dict) and l.get("d")] or ["~/.claude"]
        now = time.time()
        return [d for d in ds if os.path.isdir(expand(d)) and now - self.out.get(d, 0) > 900]

    def summarize(self, tail):
        claude = conf().get("own_claude") or shutil.which("claude") or HOME + "/.local/bin/claude"
        for login in self.logins():
            env = {k: v for k, v in os.environ.items() if k not in ("CLAUDE_CONFIG_DIR", "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDECODE",
                                                                     "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_CHILD_SESSION")}
            if login != "~/.claude":
                env["CLAUDE_CONFIG_DIR"] = expand(login)
            # A login folder can hold a long-lived token (claude setup-token), as switchboard-remote uses it.
            tok = expand(login) + "/subscription-token"
            try:
                if os.path.getsize(tok) > 0:
                    with open(tok) as f:
                        env["CLAUDE_CODE_OAUTH_TOKEN"] = f.read().strip()
            except OSError:
                pass
            code, out = run([claude, "-p", "--model", "haiku", "--no-session-persistence", "--setting-sources", "", "--strict-mcp-config"],
                            input=(R.prompt + tail).encode(), timeout=90, env=env)
            low = out.lower()
            if code != 0 and ("limit" in low or "not logged in" in low or "/login" in low):
                self.out[login] = time.time()
                continue
            if code != 0:
                return None
            return parse_summary(out)
        return None


def parse_summary(out):
    a, b = out.find("{"), out.rfind("}")
    if a < 0 or b <= a:
        return None
    j = decoded(out[a:b + 1])
    if not isinstance(j, dict):
        return None

    def s(k):
        v = j.get(k)
        return str(v) if isinstance(v, (str, int, float)) and not isinstance(v, bool) else None

    u = j.get("urgent")
    replies = []
    for r in j.get("replies") or []:
        if isinstance(r, str):
            replies.append({"label": r, "send": r})
        elif isinstance(r, dict):
            replies.append({"label": r.get("label") if isinstance(r.get("label"), str) else None,
                            "send": r.get("send") if isinstance(r.get("send"), str) else None})
    return {"title": s("title"), "said": s("said"), "next_step": s("next_step"), "kind": s("kind"),
            "urgent": u if isinstance(u, bool) else (str(u).lower() == "true" if u is not None else False), "replies": replies}


SUMMARIES = Summaries()


# MARK: The sessions here

def live_sessions():
    """The tmux sessions of switchboard-remote: id → last activity."""
    code, out = tmux("list-sessions", "-F", "#{session_name} #{session_activity}")
    if code != 0:
        return {}
    got = {}
    for l in out.splitlines():
        parts = l.split()
        if parts and parts[0].startswith("sb-"):
            got[parts[0][3:]] = float(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 0
    return got


def pane(sid):
    """The pane of a session ("=name" alone is a session, not a pane, for tmux)."""
    return "=sb-" + sid + ":"


def screen_of(sid, back=0):
    args = ["capture-pane", "-p", "-t", pane(sid)]
    if back:
        args += ["-S", str(-back)]
    code, out = tmux(*args)
    return out.rstrip("\n") if code == 0 else None


SEP = "\x1eSB-SCREEN "


def screens_of(sids):
    """Every session's screen with one tmux call (one call per session when one is gone)."""
    if not sids:
        return {}
    args = []
    for sid in sids:
        args += ["display-message", "-p", SEP + sid, ";", "capture-pane", "-p", "-t", pane(sid), ";"]
    code, out = tmux(*args[:-1])
    got = {}
    if code == 0:
        cur = None
        buf = []
        for l in out.split("\n"):
            if l.startswith(SEP):
                if cur is not None:
                    got[cur] = "\n".join(buf).rstrip("\n")
                cur, buf = l[len(SEP):], []
            elif cur is not None:
                buf.append(l)
        if cur is not None:
            got[cur] = "\n".join(buf).rstrip("\n")
    if len(got) != len(sids):
        for sid in sids:
            if sid not in got:
                s = screen_of(sid)
                if s is not None:
                    got[sid] = s
    return got


_logins = {}


def login_of(sid):
    hit = _logins.get(sid)
    if hit and time.time() - hit[1] < 120:
        return hit[0]
    code, out = tmux("show-environment", "-t", "=sb-" + sid, "SB_LOGIN")
    ld = out.strip().split("=", 1)[1] if code == 0 and "=" in out else "~/.claude"
    _logins[sid] = (ld, time.time())
    return ld


EXEC_RE = re.compile(r"^exec (?:[^ ]*/)?(agy|grok|codex) ", re.M)


def agent_of(sid, aliases):
    """The agent a session runs: from the file switchboard-remote started it with."""
    for cand in [sid] + aliases.get(sid, []):
        try:
            with open(HELPER_STATE + f"/run-{cand}.sh") as f:
                m = EXEC_RE.search(f.read())
            return m.group(1) if m else "claude"
        except OSError:
            continue
    return "claude"


def aliases_here():
    """The agent's own id → the ids switchboard-remote started it with."""
    out = {}
    for p in glob.glob(HELPER_STATE + "/alias-*"):
        try:
            with open(p) as f:
                real = f.read().strip()
        except OSError:
            continue
        out.setdefault(real, []).append(os.path.basename(p)[len("alias-"):])
    return out


def real_sid(sid):
    """The id a session has now. A new Codex, Grok or Antigravity session starts on an id we
    make; once it runs, switchboard-remote names its tmux session after the agent's own id
    (alias-<our id>). Keys the phone got for the first id still find the session."""
    try:
        with open(HELPER_STATE + f"/alias-{sid}") as f:
            real = f.read().strip()
    except OSError:
        return sid
    return real if safe_id(real) else sid


def info_of(table, sid, aliases):
    """What a table keyed by session id (started.json, names.json) says about a session, also
    under the id it started on."""
    for cand in [sid] + aliases.get(sid, []):
        if cand in table:
            return table[cand]
    return None


def mac_rows():
    """The Mac's rows for this machine's sessions (by key), whether the Mac is up (wrote them
    lately), and the whole file."""
    r = read_json(state_dir() + "/rows.json", {})
    if not isinstance(r, dict):
        r = {}
    fresh = time.time() - float(r.get("at") or 0) < float(conf().get("mac_fresh") or 150)
    return {x.get("k"): x for x in r.get("rows") or [] if isinstance(x, dict) and x.get("k")}, fresh, r


# What the Mac's row may tell about a session: its names and places, never its state.
MAC_META = ("n", "c", "lb", "bk", "pn", "pc", "pri", "gl", "vs", "br")
NEEDS = {"permission", "question", "review", "heads_up"}
ANSWERED = {"done", "info"}


class Node:
    """What this machine knows about its sessions: each scan (a second while a phone is
    connected, else every 3 s) reads every screen and builds the rows the phone gets."""

    def __init__(self):
        self.lock = threading.Lock()
        self.rows = []
        self.by_key = {}
        self.facts = {}
        self.memo = {}           # sid → (visible screen, screen with history)
        self.needs_since = {}
        self.answered_at = {}
        self.last_screens = {}   # key → visible screen (alerts read it)
        self.known = None
        self.scanned_at = 0

    def known_path(self):
        return state_dir() + "/node-sessions.json"

    def load_known(self):
        if self.known is None:
            k = read_json(self.known_path(), {})
            self.known = k if isinstance(k, dict) else {}
        return self.known

    def save_known(self):
        try:
            write_json(self.known_path(), self.known)
        except OSError:
            pass

    def scan(self):
        macrows, fresh, raw = mac_rows()
        live = live_sessions()
        aliases = aliases_here()
        screens = screens_of(list(live))
        started = read_json(state_dir() + "/started.json", {})
        names = read_json(state_dir() + "/names.json", {})
        acks = read_json(state_dir() + "/acks.json", {})
        titles = agent_titles()
        logins = {l.get("d"): l.get("lg") for l in (conf().get("logins") or raw.get("logins") or []) if isinstance(l, dict)}
        known = self.load_known()
        now = time.time()
        rows, screens_by_key, changed_known = [], {}, False
        for sid, activity in live.items():
            try:
                mac = next((macrows[k] for k in (f"{a}:{sid}" for a in KINDS) if k in macrows), {})
                kind = mac.get("a") if mac.get("a") in KINDS else agent_of(sid, aliases)
                k = f"{kind}:{sid}"
                screen = screens.get(sid) or ""
                row = self.row_of(sid, kind, k, activity, screen, mac, fresh, raw, started, names, acks, titles, logins, aliases)
                rows.append(row)
                screens_by_key[k] = screen
                info = known.get(sid) or {}
                want = {"a": kind, "ld": row.get("ld") or "~/.claude", "cwd": row["cwd"], "n": row["n"], "seen": int(now), "closed": 0}
                if {x: info.get(x) for x in ("a", "ld", "cwd", "n", "closed")} != {x: want[x] for x in ("a", "ld", "cwd", "n", "closed")} or now - info.get("seen", 0) > 300:
                    known[sid] = want
                    changed_known = True
            except Exception as e:
                log("row", sid, repr(e))
        # Sessions that stopped here: closed rows for two days (Reopen resumes them).
        renamed = {a for starts in aliases.values() for a in starts}
        for sid, info in list(known.items()):
            if sid in live:
                continue
            # The id a new Codex, Grok or Antigravity session started on: it runs on with the agent's
            # own id (its own row). Not a closed session of its own.
            if sid in renamed:
                known.pop(sid)
                changed_known = True
                continue
            if not info.get("closed"):
                info["closed"] = int(now)
                changed_known = True
            if now - info["closed"] > 2 * 86400:
                known.pop(sid)
                changed_known = True
                continue
            kind = info.get("a") or "claude"
            k = f"{kind}:{sid}"
            mac = macrows.get(k) or {}
            name = names.get(sid) or mac.get("n") or info.get("n") or "Session"
            row = {"k": k, "n": name, "a": kind, "o": False, "pk": False, "ar": False, "u": False, "st": "closed",
                   "la": int(info.get("seen") or 0), "ca": int(info["closed"]), "cwd": info.get("cwd") or "~",
                   "ld": info.get("ld") if kind == "claude" else None, "lg": self.login_label(kind, info.get("ld"), logins, mac),
                   "sf": None, "t": "", "sd": "", "ns": "", "wl": "", "rp": [], "m": None, "fa": 0, "nsn": 0}
            for f in MAC_META:
                if f in mac and f not in ("n",):
                    row[f] = mac[f]
            rows.append(row)
        if changed_known:
            self.save_known()
        keys = {r["k"] for r in rows if r["o"]}
        self.needs_since = {k: v for k, v in self.needs_since.items() if k in keys}
        self.answered_at = {k: v for k, v in self.answered_at.items() if k in keys}
        live_sids = set(live)
        self.memo = {s: v for s, v in self.memo.items() if s in live_sids}
        rows.sort(key=lambda r: (not r["o"], -(r.get("la") or 0)))
        with self.lock:
            self.rows = rows
            self.by_key = {r["k"]: r for r in rows}
            self.last_screens = screens_by_key
            self.scanned_at = now
        SUMMARIES.save()
        return rows, fresh, raw

    @staticmethod
    def login_label(kind, ld, logins, mac):
        if kind != "claude":
            return AGENT_NAMES.get(kind, kind)
        return logins.get(ld) or mac.get("lg") or (ld or "~/.claude")

    def row_of(self, sid, kind, k, activity, screen, mac, fresh, raw, started, names, acks, titles, logins, aliases):
        path = conversation_file(kind, sid)
        mtime = os.path.getmtime(path) if path and os.path.exists(path) else 0
        facts = {}
        if kind == "claude" and path:
            cached = self.facts.get(sid)
            if not cached or cached[0] != mtime:
                self.facts[sid] = (mtime, transcript_facts(path))
            facts = self.facts[sid][1]
        own = (titles.get(kind) or {}).get(sid) if kind in ("agy", "codex") else facts.get("title")
        # started.json and names.json know a new Codex, Grok or Antigravity session by the id it started on.
        st_info = info_of(started, sid, aliases) or {}
        given = info_of(names, sid, aliases)
        folder = mac.get("cwd") or (tilde(facts["cwd"]) if facts.get("cwd") else None) or st_info.get("cwd") or "~"
        name = given or mac.get("n") or st_info.get("name") or own or os.path.basename(expand(folder).rstrip("/")) or "Session"
        ld = login_of(sid) if kind == "claude" else None
        row = {"k": k, "n": name, "a": kind, "o": True, "pk": False, "ar": False, "u": False,
               "la": int(max(mtime, activity)), "ca": 0, "cwd": folder, "ld": ld, "lg": self.login_label(kind, ld, logins, mac),
               "sf": "here:" + sid, "t": "", "sd": "", "ns": "", "wl": "", "rp": [], "m": None, "el": False}
        if facts.get("branch") and facts["branch"] != "HEAD":
            row["br"] = facts["branch"]
        for f in MAC_META:
            if f in mac and f != "n":
                row[f] = mac[f]
        st = screen_state(screen)
        summary = None
        if st == "working":
            row["st"] = "working"
            row["wl"] = working_line(screen)[:160]
        elif st == "permission":
            row["st"] = "permission"
            row["ns"] = "Answer the permission dialog in the terminal."
        else:
            # The screen with its history (the summary reads the last 70 lines), only when it changed.
            memo = self.memo.get(sid)
            if memo and memo[0] == screen:
                full = memo[1]
            else:
                full = screen_of(sid, back=120) or screen
                self.memo[sid] = (screen, full)
            tail = clean_tail(full)
            skey = summary_key(full)
            mac_st = mac.get("st")
            # The Mac is up and shows this session (a terminal of it is open there): it reads the
            # screen too, so its summary holds and Haiku reads each screen once.
            mac_reads = fresh and mac.get("o") is True
            if mac_reads and mac_st and mac_st not in ("working", "permission", "reading"):
                row["st"] = mac_st
                for f in ("ns", "sd", "rp", "u", "t"):
                    if f in mac:
                        row[f] = mac[f]
            elif tail:
                summary = SUMMARIES.get(skey)
                if summary is None and not mac_reads:
                    SUMMARIES.request(k, skey, tail)
                if summary is None:
                    row["st"] = "reading"
                else:
                    kind_s = summary.get("kind") or "info"
                    if kind_s in ("question", "review", "heads_up") and acks.get(k) == skey:
                        kind_s = "handled"
                    row["st"] = kind_s
                    row["t"] = (summary.get("title") or "")[:60]
                    row["sd"] = (summary.get("said") or "")[:300]
                    row["u"] = summary.get("urgent") is True
                    nxt = summary.get("next_step") or ""
                    row["ns"] = (nxt or summary.get("said") or "")[:160]
                    if kind_s in ("question", "permission"):
                        row["rp"] = [[r.get("label") or r["send"], r["send"]] for r in (summary.get("replies") or [])[:3] if r.get("send")]
                    if not given and not mac.get("n") and not own and summary.get("title") and not st_info.get("name"):
                        row["n"] = summary["title"][:80]
            else:
                row["st"] = "info"
            row["ack_key"] = skey
        now = time.time()
        if row["st"] in NEEDS:
            self.needs_since.setdefault(k, min(row["la"] or now, now))
        else:
            self.needs_since.pop(k, None)
        if row["st"] in ANSWERED:
            self.answered_at.setdefault(k, min(row["la"] or now, now))
        elif row["st"] != "reading":
            self.answered_at.pop(k, None)
        row["nsn"] = int(self.needs_since.get(k, 0))
        row["fa"] = int(self.answered_at.get(k, 0))
        return row

    def current(self):
        with self.lock:
            return list(self.rows)

    def row(self, k):
        with self.lock:
            return self.by_key.get(k)

    def screen(self, k):
        with self.lock:
            return self.last_screens.get(k)


NODE = Node()


def phone_row(r):
    """A row as the phone gets it (no bookkeeping fields)."""
    return {k: v for k, v in r.items() if k != "ack_key"}


# MARK: Phone alerts (SBAlerts.swift): while the Mac is away or not signed in

class Alerts:
    APPROVAL_AFTER = 20
    STUCK_AFTER = 60

    def __init__(self):
        self.blocks = {}
        self.lock = threading.Lock()
        self.looked = 0

    def tick(self, rows, fresh, raw):
        now = time.time()
        if now - self.looked < 3:
            return
        self.looked = now
        # The Mac sends them for the sessions it shows while it is up and signed in (it knows when
        # you are at it); this machine sends the others.
        mac_open = {x.get("k") for x in raw.get("rows") or [] if isinstance(x, dict) and x.get("o") is True} \
            if fresh and raw.get("alerts") is True else set()
        open_keys = set()
        for r in rows:
            if not r["o"] or r.get("a") not in KINDS:
                continue
            k = r["k"]
            open_keys.add(k)
            found = self.block_of(r, NODE.screen(k) or "")
            old = self.blocks.get(k)
            if old and (found is None or old["kind"] != found[0] or old["detail"] != found[1]):
                self.end(k, old)
            if found is None:
                continue
            b = self.blocks.get(k)
            if b is None:
                b = {"id": str(uuid.uuid4()), "kind": found[0], "detail": found[1], "since": now, "sent": False, "sending": False, "retry": 0}
                self.blocks[k] = b
            b["title"] = r.get("n") or "A session"
            b["body"] = found[2]
            wait = self.APPROVAL_AFTER if b["kind"] == "approval" else self.STUCK_AFTER
            if b["sent"] or b["sending"] or k in mac_open or now - b["since"] < wait or now < b["retry"]:
                continue
            if not conf().get("key") or conf().get("report") is False:
                continue
            b["sending"] = True
            threading.Thread(target=self.send, args=(k, dict(b)), daemon=True).start()
        for k, b in list(self.blocks.items()):
            if k not in open_keys:
                self.end(k, b)

    @staticmethod
    def block_of(r, screen):
        if r["st"] == "permission":
            what = waits_for(screen) or ""
            return ("approval", what, what or "Waiting for your OK")
        if r.get("a") != "claude" or r["st"] == "working" or not screen:
            return None
        if login_failed(screen):
            return ("signed_out", "", f"{r.get('lg') or 'Its login'} is signed out. Sign in again on {name_here()}.")
        if hit_limit(screen):
            body = "Out of plan use, and no other login has room."
            line = next((l for l in reversed(last_lines(screen)) if "resets " in l.lower()), "")
            m = re.search(r"resets [^·(\n]+", line, re.I)
            if m:
                body += " It resets " + m.group(0)[len("resets "):].strip() + "."
            return ("limit", "", body)
        return None

    def end(self, k, b):
        self.blocks.pop(k, None)
        if b.get("sent"):
            threading.Thread(target=self.dismiss, args=(b,), daemon=True).start()

    def send(self, k, b):
        body = {"id": b["id"], "title": b["title"], "body": b["body"], "kind": b["kind"], "mac": machine_id(), "k": k}
        status, _ = simplero("POST", "switchboard/alerts", body)
        cur = self.blocks.get(k)
        ok = 200 <= status < 300
        if cur is None or cur["id"] != b["id"]:
            if ok:
                self.dismiss(b)
            return
        cur["sending"] = False
        if ok:
            cur["sent"] = True
            log(f"alert for “{b['title']}” ({b['kind']}): sent")
        else:
            cur["retry"] = time.time() + 120
            log(f"alert for “{b['title']}” not sent: Simplero answered {status}")

    def dismiss(self, b):
        simplero("DELETE", "switchboard/alerts/" + b["id"], None)


ALERTS = Alerts()


# MARK: WebSocket (RFC 6455), just what the phone needs

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


class Closed(Exception):
    pass


async def handshake(reader, writer):
    head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 15)
    ls = head.decode("latin-1").split("\r\n")
    headers = {}
    for l in ls[1:]:
        if ":" in l:
            a, b = l.split(":", 1)
            headers[a.strip().lower()] = b.strip()
    key = headers.get("sec-websocket-key")
    if not key or "websocket" not in headers.get("upgrade", "").lower():
        writer.write(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
        await writer.drain()
        raise Closed()
    accept = base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()
    writer.write(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                  f"Sec-WebSocket-Accept: {accept}\r\n\r\n").encode())
    await writer.drain()


async def recv(reader, writer, lock):
    """One whole message (text), answering pings on the way."""
    parts = []
    while True:
        h = await reader.readexactly(2)
        fin, op = h[0] & 0x80, h[0] & 0x0F
        masked, n = h[1] & 0x80, h[1] & 0x7F
        if n == 126:
            n = int.from_bytes(await reader.readexactly(2), "big")
        elif n == 127:
            n = int.from_bytes(await reader.readexactly(8), "big")
        if n > (2 << 20):
            raise Closed()
        mask = await reader.readexactly(4) if masked else b""
        data = await reader.readexactly(n)
        if masked:
            data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
        if op == 8:
            raise Closed()
        if op == 9:
            await send_frame(writer, lock, 10, data)
            continue
        if op == 10:
            continue
        parts.append(data)
        if fin:
            return b"".join(parts).decode("utf-8", "replace")


async def send_frame(writer, lock, op, data):
    n = len(data)
    head = bytes([0x80 | op])
    if n < 126:
        head += bytes([n])
    elif n < 65536:
        head += bytes([126]) + n.to_bytes(2, "big")
    else:
        head += bytes([127]) + n.to_bytes(8, "big")
    async with lock:
        writer.write(head + data)
        await writer.drain()


# MARK: Who may come in

TAILSCALE_APP = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"


def tailscale(args):
    """The Tailscale CLI. On a Mac it is the app's; it acts as a command only with TERM set."""
    exe = shutil.which("tailscale") or (TAILSCALE_APP if os.path.exists(TAILSCALE_APP) else "tailscale")
    env = dict(os.environ)
    env.setdefault("TERM", "xterm-256color")
    return run([exe] + args, timeout=8, env=env)


_ts = {}


def ts_login(ip=None):
    key = ip or "self"
    hit = _ts.get(key)
    if hit and time.time() - hit[1] < 600:
        return hit[0]
    login = None
    if ip:
        code, out = tailscale(["whois", "--json", ip])
        if code == 0:
            try:
                login = (json.loads(out).get("UserProfile") or {}).get("LoginName")
            except ValueError:
                pass
    else:
        code, out = tailscale(["status", "--json", "--peers=false"])
        if code == 0:
            try:
                j = json.loads(out)
                uid = str((j.get("Self") or {}).get("UserID"))
                login = ((j.get("User") or {}).get(uid) or {}).get("LoginName")
            except ValueError:
                pass
    if login:
        _ts[key] = (login, time.time())
    return login


def ts_self():
    code, out = tailscale(["status", "--json", "--peers=false"])
    if code != 0:
        return None, None
    try:
        s = json.loads(out).get("Self") or {}
        ips = [x for x in s.get("TailscaleIPs") or [] if ":" not in x]
        return (ips[0] if ips else None), (s.get("DNSName") or "").rstrip(".") or None
    except ValueError:
        return None, None


def is_tailscale(ip):
    if ip.startswith("::ffff:"):
        ip = ip[7:]
    parts = ip.split(".")
    if len(parts) == 4 and all(p.isdigit() for p in parts):
        a, b = int(parts[0]), int(parts[1])
        return a == 100 and 64 <= b <= 127
    return ip.lower().startswith("fd7a:115c:a1e0:")


_verified = {}


def who_is(key, server):
    """The Simplero person of a mobile API key: (id, name), "rejected" or None (no answer)."""
    c = conf()
    h = hashlib.sha256((server + " " + key).encode()).hexdigest()
    if c.get("test_key_sha256") and hashlib.sha256(key.encode()).hexdigest() == c["test_key_sha256"]:
        o = c.get("owner") or {}
        return (o.get("id"), o.get("name") or "you")
    hit = _verified.get(h)
    if hit and time.time() - hit[1] < 6 * 3600:
        return hit[0]
    req = urllib.request.Request(server + "/api/mobile/v1/users/me", headers={"X-API-Key": key, "Accept": "application/json", "User-Agent": "Switchboard/1"})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            j = json.load(r)
        p = (j.get("id"), j.get("name") or "you")
        _verified[h] = (p, time.time())
        return p
    except urllib.error.HTTPError as e:
        return "rejected" if e.code in (401, 403) else None
    except (OSError, ValueError):
        return None


# MARK: One phone

KEYS = {"esc": "Escape", "enter": "Enter", "tab": "Tab", "shift-tab": "BTab", "backspace": "BSpace", "space": "Space",
        "up": "Up", "down": "Down", "right": "Right", "left": "Left", "ctrl-c": "C-c"}
PHONE_SENDS = {}   # the phone's message id ("cid") → (what was typed, or None while typing; when)


def available_agents():
    out = [{"a": "claude", "n": "Claude"}]
    for a in ("codex", "grok", "agy"):
        exe = (expand(conf()["agents"]) + "/" + a) if conf().get("agents") else shutil.which(a)
        if exe and os.path.exists(exe):
            out.append({"a": a, "n": AGENT_NAMES[a]})
    return out


def logins_here(raw):
    ls = conf().get("logins") or raw.get("logins") or [{"d": "~/.claude", "lg": "~/.claude", "email": ""}]
    here = [l for l in ls if isinstance(l, dict) and l.get("d") and os.path.isdir(expand(l["d"]))]
    return here or [{"d": "~/.claude", "lg": "~/.claude", "email": ""}]


class Phone:
    def __init__(self, reader, writer):
        self.reader, self.writer = reader, writer
        self.lock = asyncio.Lock()
        self.person = None
        self.merges = False
        self.sent_rows = {}
        self.watch = None
        self.uploads = {}
        self.peer = (writer.get_extra_info("peername") or ("", 0))[0]

    async def send(self, obj):
        await send_frame(self.writer, self.lock, 1, json.dumps(obj).encode())

    async def reply(self, msg, ok, message, **extra):
        if msg.get("id") is None:
            return
        r = dict(extra)
        r.update({"t": "r", "id": msg.get("id"), "ok": ok, "msg": message})
        await self.send(r)

    async def serve(self):
        try:
            await handshake(self.reader, self.writer)
            asyncio.get_running_loop().call_later(30, self.too_slow)
            while True:
                raw = await recv(self.reader, self.writer, self.lock)
                try:
                    msg = json.loads(raw)
                except ValueError:
                    continue
                if isinstance(msg, dict):
                    try:
                        await self.handle(msg)
                    except Closed:
                        raise
                    except Exception as e:
                        log("request", msg.get("t"), repr(e))
                        await self.reply(msg, False, "Something went wrong on this machine.")
        except (Closed, asyncio.IncompleteReadError, ConnectionError, asyncio.TimeoutError, asyncio.LimitOverrunError):
            pass
        finally:
            PHONES.discard(self)
            try:
                self.writer.close()
            except Exception:
                pass

    def too_slow(self):
        if self.person is None:
            try:
                self.writer.close()
            except Exception:
                pass

    async def deny(self, why):
        await self.send({"t": "denied", "why": why})
        try:
            await send_frame(self.writer, self.lock, 8, (1008).to_bytes(2, "big"))
        except Exception:
            pass
        raise Closed()

    async def handle(self, msg):
        t = msg.get("t")
        if t == "hello":
            if self.person is None:
                await self.sign_in(msg)
            return
        if self.person is None:
            return
        if t == "ping":
            await self.send({"t": "pong"})
        elif t == "watch":
            k = msg.get("k")
            if not k:
                self.watch = None
            elif self.watch and self.watch["k"] == k:
                self.watch["screen"] = msg.get("screen", True)
            else:
                kind, _, sid = k.partition(":")
                self.watch = {"k": k, "sid": sid, "kind": kind if kind in KINDS else "claude", "screen": msg.get("screen", True),
                              "reader": None, "last_screen": "", "looked": 0, "since": time.time(), "none_sent": False, "busy": False}
                await self.poll_watch()
        elif t == "screen":
            if self.watch:
                self.watch["screen"] = msg.get("on", True)
                self.watch["last_screen"] = ""
                await self.poll_watch()
        elif t == "send":
            await self.send_text(msg)
        elif t == "keys":
            await self.keys(msg)
        elif t == "put":
            await self.put(msg)
        elif t == "new":
            await self.new(msg)
        elif t == "op":
            await self.op(msg)
        elif t == "search":
            await self.search(msg)
        else:
            await self.reply(msg, False, f"Unknown request “{t}”.")

    async def sign_in(self, msg):
        key = msg.get("key") or ""
        if not key:
            await self.deny("Sign in with Simplero first.")
        server = (msg.get("server") or "https://simplero.com").rstrip("/")
        c = conf()
        servers = ["https://simplero.com"] + ([c["server"].rstrip("/")] if c.get("server") else [])
        if server not in servers:
            await self.deny(f"This machine does not take sign-ins from {server}.")
        loop = asyncio.get_running_loop()
        if self.peer not in ("127.0.0.1", "::1"):
            if not is_tailscale(self.peer):
                await self.deny("Not on Tailscale.")
            mine, theirs = await loop.run_in_executor(None, ts_login), await loop.run_in_executor(None, ts_login, self.peer)
            if not mine or mine != theirs:
                await self.deny("This device does not belong to this machine's Tailscale login.")
        p = await loop.run_in_executor(None, who_is, key, server)
        if p == "rejected":
            await self.deny("Simplero did not accept the sign-in. Sign out and sign in again.")
        if p is None:
            await self.deny("This machine could not reach Simplero to check your sign-in. Try again in a moment.")
        owner = c.get("owner") or {}
        if not owner.get("id") or owner.get("id") != p[0]:
            await self.deny(f"This machine's Switchboard belongs to {owner.get('name') or 'someone else'}'s Simplero login.")
        self.person = p
        # A phone that merges the Mac's rows with this machine's: it lists every session here.
        self.merges = msg.get("merge") is True
        _, _, raw = mac_rows()
        await self.send({"t": "welcome", "v": 1, "mac": name_here(), "user": p[1], "node": True,
                         "logins": logins_here(raw), "folders": raw.get("folders") or c.get("folders") or ["~"], "machines": [],
                         "conv": KINDS, "agents": available_agents()})
        await self.push_sessions(force=True)

    async def push_sessions(self, force=False, current=None, fresh=None):
        if current is None:
            current = NODE.current()
        if fresh is None:
            fresh = mac_rows()[1]
        # A phone from before the node gets the sessions the Mac lists from the Mac while it is up
        # (no session twice); a newer one merges them and talks to this machine for them.
        if self.merges or not fresh:
            rows = current
        else:
            macrows = mac_rows()[0]
            rows = [r for r in current if r["k"] not in macrows]
        full = force or not self.sent_rows
        now, changed = {}, []
        for r in rows:
            r = phone_row(r)
            d = json.dumps(r, sort_keys=True)
            now[r["k"]] = d
            if full or self.sent_rows.get(r["k"]) != d:
                changed.append(r)
        gone = [k for k in self.sent_rows if k not in now]
        if not full and not changed and not gone:
            return
        self.sent_rows = now
        await self.send({"t": "sessions", "full": full, "s": changed, "gone": gone, "at": int(time.time()), "use": {}, "machines": []})

    async def poll_watch(self):
        w = self.watch
        if not w or w["busy"]:
            return
        w["busy"] = True
        try:
            await self._poll_watch(w)
        finally:
            w["busy"] = False

    async def _poll_watch(self, w):
        loop = asyncio.get_running_loop()
        # A new Codex, Grok or Antigravity session runs on with the agent's own id now: the phone
        # follows it to its new key (as the Mac's "moved"), instead of a closed session.
        real = await loop.run_in_executor(None, real_sid, w["sid"])
        if real != w["sid"]:
            to = f'{w["kind"]}:{real}'
            await self.send({"t": "moved", "from": w["k"], "to": to})
            w.update({"k": to, "sid": real, "reader": None, "looked": 0, "none_sent": False, "since": time.time(), "last_screen": ""})
        sid, k, kind = w["sid"], w["k"], w["kind"]
        if w["screen"] or (kind != "claude" and w["reader"] is None):
            screen = await loop.run_in_executor(None, screen_of, sid)
            if screen is not None and screen != w["last_screen"]:
                w["last_screen"] = screen
                await self.send({"t": "screen", "k": k, "text": screen})
        if w["reader"] is None:
            if kind != "claude" and not w["none_sent"] and time.time() - w["since"] >= 10:
                w["none_sent"] = True
                await self.send({"t": "conv", "k": k, "reset": True, "items": [], "none": True})
            if time.time() - w["looked"] < 3:
                return
            w["looked"] = time.time()
            path = await loop.run_in_executor(None, conversation_file, kind, sid)
            if not path:
                return
            reader = Reader(path, kind)
            items = await loop.run_in_executor(None, reader.start)
            if self.watch is not w:
                return
            w["reader"] = reader
            await self.send({"t": "conv", "k": k, "reset": True, "items": items[-160:]})
        else:
            changed = await loop.run_in_executor(None, w["reader"].poll)
            if changed and self.watch is w:
                await self.send({"t": "conv", "k": k, "items": changed})

    def live_sid(self, msg):
        sid = (msg.get("k") or "").split(":", 1)[-1]
        if not safe_id(sid):
            return None
        sid = real_sid(sid)
        return sid if sid in live_sessions() else None

    def phone_files(self, msg):
        root = state_dir() + "/phone/"
        return [p for p in msg.get("files") or [] if isinstance(p, str) and p.startswith(root) and "/../" not in p and os.path.exists(p)]

    async def send_text(self, msg):
        # A message the phone sends again (it did not hear the answer): answer, do not type it twice.
        cid = msg.get("cid") if isinstance(msg.get("cid"), str) and msg.get("cid") else None
        cid = cid[:64] if cid else None
        if cid and cid in PHONE_SENDS:
            typed_text = PHONE_SENDS[cid][0]
            if typed_text is None:
                return await self.reply(msg, False, "Still sending it.", busy=True)
            return await self.reply(msg, True, "Sent.", text=typed_text, dup=True)
        sid = await asyncio.get_running_loop().run_in_executor(None, self.live_sid, msg)
        if not sid:
            return await self.reply(msg, False, "That session is not running. Reopen it first.")
        text = (msg.get("text") or "").strip()
        files = self.phone_files(msg)
        if not text and not files:
            return await self.reply(msg, False, "Nothing to send.")
        body = "\n\n".join(x for x in [text, "\n".join(files)] if x)
        if cid:
            note_send(cid, None)
        ok = await asyncio.get_running_loop().run_in_executor(None, paste, sid, body)
        if cid:
            if ok:
                note_send(cid, body)
            else:
                PHONE_SENDS.pop(cid, None)
        await self.reply(msg, ok, "Sent." if ok else "That terminal is gone.", text=body)

    async def keys(self, msg):
        sid = await asyncio.get_running_loop().run_in_executor(None, self.live_sid, msg)
        if not sid:
            return await self.reply(msg, False, "That session is not running. Reopen it first.")
        for n in msg.get("keys") or []:
            if n in KEYS:
                tmux("send-keys", "-t", pane(sid), KEYS[n])
            elif isinstance(n, str) and len(n) == 1 and n.isascii() and n.isalnum():
                tmux("send-keys", "-t", pane(sid), "-l", n)
            else:
                return await self.reply(msg, False, f"Unknown key “{n}”.")
        await self.reply(msg, True, "Sent.")

    async def put(self, msg):
        up = (msg.get("up") or "").lower()
        if len(up) != 36 or not re.fullmatch(r"[0-9a-f-]{36}", up):
            return await self.reply(msg, False, "Which file?")
        seq = msg.get("seq", -1)
        try:
            data = base64.b64decode(msg.get("data") or "", validate=True)
        except ValueError:
            return await self.reply(msg, False, "That part of the file did not arrive whole.")
        if seq == 0:
            clean_phone_files()
            d = state_dir() + "/phone/" + up
            os.makedirs(d, exist_ok=True)
            name = os.path.basename((msg.get("name") or "").replace(":", "-")).strip().lstrip(".")
            if len(name) > 120:
                ext = os.path.splitext(name)[1]
                name = name[:110] + ext
            path = d + "/" + (name or "file")
            open(path, "wb").close()
            self.uploads[up] = [path, 0, 0]
        u = self.uploads.get(up)
        if not u or u[1] != seq:
            self.uploads.pop(up, None)
            return await self.reply(msg, False, "A part of the file went missing. Send it again.")
        u[2] += len(data)
        if u[2] > 500 << 20:
            self.uploads.pop(up, None)
            shutil.rmtree(os.path.dirname(u[0]), ignore_errors=True)
            return await self.reply(msg, False, "That file is too big (more than 500 MB).")
        with open(u[0], "ab") as f:
            f.write(data)
        u[1] += 1
        if msg.get("last"):
            self.uploads.pop(up, None)
            await self.reply(msg, True, "Saved.", path=u[0])
        else:
            await self.reply(msg, True, "")

    async def new(self, msg):
        here = name_here()
        machine = msg.get("machine")
        if machine and machine != here:
            return await self.reply(msg, False, f"This is {here}: start it on {machine} from there.")
        agent = msg.get("agent") or "claude"
        if agent not in [a["a"] for a in available_agents()]:
            return await self.reply(msg, False, f"{here} cannot start “{agent}”.")
        login = msg.get("login") or "~/.claude"
        if agent == "claude" and login not in [l["d"] for l in logins_here(mac_rows()[2])]:
            return await self.reply(msg, False, f"There is no login {login} on {here}.")
        folder = (msg.get("cwd") or "~").strip() or "~"
        if not os.path.isdir(expand(folder)):
            return await self.reply(msg, False, f"There is no folder {folder} on {here}.")
        sid = str(uuid.uuid4())
        text = "\n\n".join(x for x in [(msg.get("prompt") or "").strip(), "\n".join(self.phone_files(msg))] if x)
        args = ["start", sid, login if agent == "claude" else "-", folder, "new"]
        if text:
            first = state_dir() + f"/first-{sid}.txt"
            with open(first, "w") as f:
                f.write(" " + text if text.startswith("-") else text)
            args.append(first)
        # The name you gave (one line, at most 80 characters), as on the Mac: Claude's --name, the
        # others' /rename. With none, Codex, Grok and Antigravity get their folder's (Codex finds its
        # id by its name); Claude's summary names it.
        label = " ".join(str(msg.get("name") or "").split())[:80] or None
        name = label or ((os.path.basename(expand(folder).rstrip("/")) or "Session") if agent != "claude" else None)
        code, out = await asyncio.get_running_loop().run_in_executor(None, lambda: helper(*args, agent=agent, name=name))
        if code != 0:
            return await self.reply(msg, False, (out.strip().splitlines() or [f"{AGENT_NAMES.get(agent, agent)} did not start."])[-1])
        started = read_json(state_dir() + "/started.json", {})
        started[sid] = {"cwd": folder, "login": login, "at": time.time(), "agent": agent}
        if label:
            started[sid]["name"] = label
        write_json(state_dir() + "/started.json", started)
        await self.reply(msg, True, f"Started on {here}.", sf="here:" + sid, k=f"{agent}:{sid}")
        await rescan_and_push()

    async def search(self, msg):
        q = (msg.get("q") or "").strip().lower()
        words = q.split()
        if not words:
            return await self.reply(msg, True, "", s=[], conv=[])
        hits = []
        for r in NODE.current():
            hay = " \n ".join(x for x in [r.get("n"), r.get("t"), r.get("gl"), r.get("sd")] if x).lower()
            if all(w in hay for w in words):
                hits.append(phone_row(r))
        await self.reply(msg, True, "", s=hits[:40], conv=[])

    async def op(self, msg):
        name = msg.get("op") or ""
        k = msg.get("k") or msg.get("key") or ""
        kind, _, sid = k.partition(":")
        here = name_here()
        if not safe_id(sid):
            return await self.reply(msg, False, "Which session?")
        loop = asyncio.get_running_loop()
        # A key from before the agent's own id was known: the session it is now.
        real = await loop.run_in_executor(None, real_sid, sid)
        if real != sid:
            sid, k = real, f"{kind}:{real}"
        if name in ("close", "done", "park"):
            macrows, fresh, _ = mac_rows()
            mrow = macrows.get(k) or {}
            if name in ("done", "park") and mrow.get("pn") is not None:
                return await self.reply(msg, False, f"“{mrow.get('n') or 'This session'}” is pinned, so it is never "
                                        + ("moved to the Archive" if name == "done" else "parked") + ". Unpin it on your Mac first.")
            # Your Mac does the same there (its tabs close, Done moves it to the Archive): it reads
            # ops.json when it sees the agent end, and answers in ops-ack.json.
            oid = note_op(k, name)
            if sid in live_sessions():
                await loop.run_in_executor(None, lambda: helper("stop", sid))
            shown = fresh and mrow.get("o") is True
            log(f"op {name} {k}" + (" (the Mac shows it: waiting for it)" if shown else ""))
            if shown:
                ack = await wait_op_ack(k, oid, 15)
                if ack is None:
                    return await self.reply(msg, False, f"It stopped on {here}, but your Mac did not close its tab. "
                                            + "Your Mac tries again within a minute.")
                await self.reply(msg, bool(ack.get("ok")), ack.get("msg") or "")
                return await rescan_and_push()
            text = {"done": f"Closed on {here}. Your Mac moves it to the Archive.",
                    "park": "Parked. Reopen resumes it."}.get(name, "Closed. Its conversation stays: Reopen resumes it.")
            await self.reply(msg, True, text)
            return await rescan_and_push()
        if name == "ack":
            row = NODE.row(k)
            acks = read_json(state_dir() + "/acks.json", {})
            if row and row.get("ack_key"):
                acks[k] = row["ack_key"]
                write_json(state_dir() + "/acks.json", acks)
            await self.reply(msg, True, "")
            return await rescan_and_push()
        if name == "rename":
            n = (msg.get("name") or "").strip()[:80]
            if not n:
                return await self.reply(msg, False, "Which name?")
            names = read_json(state_dir() + "/names.json", {})
            names[sid] = n
            write_json(state_dir() + "/names.json", names)
            await self.reply(msg, True, "Renamed.")
            return await rescan_and_push()
        if name in ("open", "unpark", "resume_conv", "restore"):
            if sid in live_sessions():
                return await self.reply(msg, True, "It runs.")
            info = (NODE.load_known().get(sid) or {})
            agent = info.get("a") or (kind if kind in KINDS else "claude")
            login = info.get("ld") or "~/.claude"
            folder = info.get("cwd") or "~"
            code, out = await loop.run_in_executor(None, lambda: helper("start", sid, login if agent == "claude" else "-", folder, "resume", agent=agent))
            if code != 0:
                return await self.reply(msg, False, (out.strip().splitlines() or ["It did not start again."])[-1])
            await self.reply(msg, True, f"Resumed on {here}.")
            return await rescan_and_push()
        await self.reply(msg, False, f"Only Switchboard on your Mac can do “{name}”: {here} cannot.")


def note_op(k, name):
    """The phone's Close, Done or Park for a session, for your Mac (ops.json): it does the same
    there. Ops your Mac answered (ops-ack.json) and ops older than a week leave."""
    now = time.time()
    path = state_dir() + "/ops.json"
    ops = read_json(path, {})
    acks = read_json(state_dir() + "/ops-ack.json", {})
    if not isinstance(ops, dict):
        ops = {}
    if not isinstance(acks, dict):
        acks = {}
    ops = {x: o for x, o in ops.items() if isinstance(o, dict) and now - float(o.get("at") or 0) < 7 * 86400
           and (acks.get(x) or {}).get("id") != o.get("id")}
    oid = uuid.uuid4().hex
    ops[k] = {"op": name, "at": now, "id": oid, "sid": k.partition(":")[2]}
    write_json(path, ops)
    return oid


async def wait_op_ack(k, oid, timeout):
    """Your Mac's answer to an op (ops-ack.json): {"ok", "msg"}, or None when it did not answer in time."""
    end = time.time() + timeout
    while time.time() < end:
        a = read_json(state_dir() + "/ops-ack.json", {})
        hit = a.get(k) if isinstance(a, dict) else None
        if isinstance(hit, dict) and hit.get("id") == oid:
            return hit
        await asyncio.sleep(0.3)
    return None


def note_send(cid, text):
    now = time.time()
    for c in [c for c, v in PHONE_SENDS.items() if now - v[1] > 86400]:
        PHONE_SENDS.pop(c, None)
    PHONE_SENDS[cid] = (text, now)


def clean_phone_files():
    """Files from the phone stay a week (a session may read them again later), then go."""
    root = state_dir() + "/phone"
    old = time.time() - 7 * 86400
    for d in glob.glob(root + "/*"):
        try:
            if os.path.getmtime(d) < old:
                shutil.rmtree(d, ignore_errors=True)
        except OSError:
            pass


def paste(sid, text):
    buf = "sbphone-" + uuid.uuid4().hex[:8]
    if tmux("load-buffer", "-b", buf, "-", input=text.encode())[0] != 0:
        return False
    if tmux("paste-buffer", "-p", "-d", "-b", buf, "-t", pane(sid))[0] != 0:
        return False
    time.sleep(0.2)
    return tmux("send-keys", "-t", pane(sid), "Enter")[0] == 0


PHONES = set()
_scan_lock = None


async def rescan_and_push():
    async with _scan_lock:
        rows, fresh, raw = await asyncio.get_running_loop().run_in_executor(None, NODE.scan)
    ALERTS.tick(rows, fresh, raw)
    for p in [p for p in PHONES if p.person]:
        try:
            await p.push_sessions(current=rows, fresh=fresh)
        except Exception:
            pass


async def ticker():
    last = 0
    while True:
        await asyncio.sleep(0.5)
        signed = any(p.person for p in PHONES)
        # A second while a phone is connected; every 3 s for the alerts and summaries otherwise.
        if time.time() - last >= (1 if signed else 3):
            last = time.time()
            try:
                await rescan_and_push()
            except Exception as e:
                log("scan:", repr(e))
        for p in list(PHONES):
            if p.person and p.watch:
                try:
                    await p.poll_watch()
                except Exception:
                    pass


# MARK: Telling Simplero where this machine is

def machine_id():
    path = state_dir() + "/serve-machine-id"
    try:
        with open(path) as f:
            s = f.read().strip()
            if s:
                return s
    except OSError:
        pass
    s = str(uuid.uuid4())
    os.makedirs(state_dir(), exist_ok=True)
    with open(path, "w") as f:
        f.write(s)
    return s


def simplero(method, path, body):
    """A call to Simplero's mobile API with the key the Mac gave this machine: (status, json)."""
    c = conf()
    server = (c.get("server") or "https://simplero.com").rstrip("/")
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(server + "/api/mobile/v1/" + path, data=data, method=method,
                                 headers={"X-API-Key": c.get("key") or "", "Content-Type": "application/json", "Accept": "application/json",
                                          "User-Agent": f"SwitchboardNode/{VERSION}"})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            raw = r.read()
            return r.status, (decoded(raw.decode("utf-8", "replace")) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, None
    except (OSError, ValueError):
        return 0, None


_status = {"report": None, "reported_at": 0}


def report():
    c = conf()
    if not c.get("key") or c.get("report") is False:
        _status["report"] = "no sign-in" if not c.get("key") else "off"
        return
    ip, dns = ts_self()
    body = {"name": name_here(), "port": int(c.get("port") or 4480), "app_build": int(c.get("build") or 0)}
    if ip:
        body["tailscale_ip"] = ip
    if dns:
        body["tailscale_name"] = dns
    status, _ = simplero("PUT", "switchboard/machines/" + machine_id(), body)
    _status["report"] = status
    if 200 <= status < 300:
        _status["reported_at"] = int(time.time())
    else:
        log("report: Simplero answered", status)


def write_status():
    """What this node does, for the Mac and for checks (no secrets)."""
    try:
        write_json(state_dir() + "/node.json", {"v": VERSION, "at": int(time.time()), "name": name_here(), "port": int(conf().get("port") or 4480),
                                                 "report": _status["report"], "reported_at": _status["reported_at"],
                                                 "phones": sum(1 for p in PHONES if p.person), "sessions": len(NODE.current())})
    except OSError:
        pass


async def reporter():
    while True:
        await asyncio.get_running_loop().run_in_executor(None, report)
        write_status()
        await asyncio.sleep(120)


async def main():
    global R, _scan_lock
    R = Rules(rules_path())
    _scan_lock = asyncio.Lock()
    c = conf()
    port = int(c.get("port") or 4480)
    hosts = ["127.0.0.1"]
    if not c.get("loopback_only"):
        ip, _ = ts_self()
        if not ip:
            # Tailscale is not up yet: the service starts this again in a moment.
            log("no Tailscale address yet")
            sys.exit(1)
        hosts.append(ip)

    async def accept(reader, writer):
        p = Phone(reader, writer)
        PHONES.add(p)
        await p.serve()

    servers = []
    for h in hosts:
        try:
            servers.append(await asyncio.start_server(accept, h, port, limit=4 << 20))
        except OSError as e:
            log(f"listen {h}:{port}:", e)
    if not servers:
        log("nothing to listen on")
        sys.exit(1)
    log(f"switchboard node {VERSION} ({name_here()}) on {', '.join(hosts)} port {port}")
    asyncio.create_task(ticker())
    asyncio.create_task(reporter())
    await asyncio.Event().wait()


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "version":
        print(VERSION)
        sys.exit(0)
    asyncio.run(main())
