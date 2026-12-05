# The browser's keyboard keys in a Chrome tab and a Safari tab: copy, cut, paste, paste as plain
# text, select all, undo, redo, the text keys in fields, Tab, Return, Escape, the page's own keys,
# find, the address field, reload, zoom, developer tools, and Switchboard's keys while a page has
# the keyboard. On the QA machine only, never on a Mac where a person works.
#
#   python3 keyqa.py chrome|safari [--only a,b] [--app GSQKB] [--nokey] [--via keypost]
#
# One engine per run (each run starts its own copy: a Safari run after a Chrome run in the same
# copy lost its typed keys on a locked screen). Needs, next to this file: keypost (cef/keypost.c,
# built), and the copy one folder up (GSQK.app, or --app NAME; bundle id .qak, data folder
# ./data). The copy starts and stops by one checked PID.
#
# The keys: by default the copy's /sb/keypress puts real key events (from key codes of this
# machine's layout, Dvorak too) in its own event queue, so they take the app's whole key path.
# A locked screen lets no app be in front, so the copy is told its window is the key window
# (SessionsKeys.pretendKeyWindow). --nokey leaves that out. --via keypost posts CGEvents from
# outside instead (needs an unlocked screen with the copy in front).
import os, sys, json, time, threading, subprocess, http.server, socketserver, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
D = os.path.dirname(HERE)
# --app NAME: another copy (GSQKB.app: the build before the fix), same bundle id and data folder.
APP = D + '/' + (sys.argv[sys.argv.index('--app') + 1] if '--app' in sys.argv else 'GSQK') + '.app'
BUNDLE = 'com.simplero.ghostty-sessions.qak'
EXE = APP + '/Contents/MacOS/ghostty'
DATA = HERE + '/data'
API = HERE + '/api.json'
WEB = HERE + '/web'
KEYPOST = HERE + '/keypost'
PORT = 8779

SF = {}       # the session under test: {'sf': terminal id}
results = {}   # (engine, key, place) → 'ok' | 'FAIL: …' | 'n/a: …'
fails = []

def check(engine, key, place, ok, extra=''):
    name = f'{engine} · {key} · {place}'
    print(('PASS ' if ok else 'FAIL ') + name + (' · ' + str(extra) if extra != '' else ''), flush=True)
    results[(engine, key, place)] = 'ok' if ok else 'FAIL'
    if not ok: fails.append(name)

def note(engine, key, place, text):
    print(f'NOTE {engine} · {key} · {place} · {text}', flush=True)
    results[(engine, key, place)] = text

def sh(c): return subprocess.run(c, shell=True, capture_output=True, text=True).stdout.strip()
def alive(p): return bool(p) and subprocess.run(['kill', '-0', str(p)], capture_output=True).returncode == 0
def wait(f, t=20, step=0.2):
    end = time.time() + t
    while time.time() < end:
        try:
            v = f()
            if v: return v
        except Exception: pass
        time.sleep(step)
    return None

# ---- The test page: a text field, a text area, an editable part, text to select, a form, rich
# text to copy, and a key log. The page's own keys: ⌘K, ⌘S, ⌘↩ (each calls preventDefault).
# window.take = ['ctrl+g', 'cmd+j', …]: the page takes those keys instead (preventDefault), and
# no others; window.take = []: the page takes no key at all.
PAGE = """<!doctype html><meta charset=utf-8><title>Keys</title>
<style>body{font:16px -apple-system;margin:20px} input,textarea,#ce{display:block;margin:8px 0;width:400px;font:16px monospace}
textarea{height:80px} #ce{border:1px solid #888;min-height:40px;padding:4px}</style>
<body>
<p id=sel>Select this sentence please.</p>
<p id=rich><b>Bold</b> and plain</p>
<input id=f value="">
<textarea id=t></textarea>
<div id=ce contenteditable=true></div>
<form id=form><input id=ff><button id=go>Go</button></form>
<input id=f2>
<script>
window.load_id = Math.random();
window.klog = []; window.events = [];
const id = e => (e && e.id) || (e && e.tagName) || '';
addEventListener('keydown', e => {
  klog.push({k: e.key, m: e.metaKey, s: e.shiftKey, a: e.altKey, c: e.ctrlKey, t: id(e.target)});
  const combo = (e.ctrlKey ? 'ctrl+' : '') + (e.altKey ? 'opt+' : '') + (e.shiftKey ? 'shift+' : '') + (e.metaKey ? 'cmd+' : '') + e.key.toLowerCase();
  if (window.take) { if (window.take.includes(combo)) { events.push('took:' + combo); e.preventDefault(); } return; }
  if (e.metaKey && !e.shiftKey && !e.altKey && (e.key === 'k' || e.key === 's' || e.key === 'Enter')) {
    events.push('app:' + e.key); e.preventDefault();
  }
}, true);
for (const t of ['copy', 'cut', 'paste']) addEventListener(t, e => {
  const d = e.clipboardData; events.push(t + ':' + (t === 'paste' && d ? JSON.stringify([d.getData('text/plain'), d.getData('text/html').includes('<b')]) : ''));
}, true);
document.getElementById('form').addEventListener('submit', e => { events.push('submit'); e.preventDefault(); });
</script></body>"""

os.makedirs(WEB, exist_ok=True)
open(WEB + '/keys.html', 'w').write(PAGE)
open(WEB + '/other.html', 'w').write("<!doctype html><meta charset=utf-8><title>Other</title><body><h1>Other</h1></body>")
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(s, *a, **k): super().__init__(*a, directory=WEB, **k)
    def log_message(s, *a): pass
class TS(socketserver.ThreadingMixIn, socketserver.TCPServer): daemon_threads = True; allow_reuse_address = True
threading.Thread(target=lambda: TS(('127.0.0.1', PORT), H).serve_forever(), daemon=True).start()
U = lambda p: f'http://127.0.0.1:{PORT}/{p}'

# ---- The copy
def info(): return json.load(open(API))
def call(m, p, b=None, t=60):
    i = info()
    r = urllib.request.Request(f"http://127.0.0.1:{i['port']}{p}", method=m, data=json.dumps(b).encode() if b is not None else None,
                               headers={'x-token': i['token'], 'content-type': 'application/json'})
    return json.load(urllib.request.urlopen(r, timeout=t))
def mainpid():
    # The copy's own process: its executable's path, checked (no command lines read).
    for p in sh(f"pgrep -f '{EXE}$'").split():
        if sh(f'ps -o comm= -p {p}') == EXE: return p
    return ''
def helpers():
    # The copy's Chrome helpers: each checked by its executable's path.
    fw = APP + '/Contents/Frameworks/'
    return [p for p in sh(f"pgrep -f '{fw}'").split() if sh(f'ps -o comm= -p {p}').startswith(fw) and 'Helper' in sh(f'ps -o comm= -p {p}')]
ENV = {'SWITCHBOARD_QUIET': '1', 'SESSIONS_API_INFO': API, 'SWITCHBOARD_DATA': DATA, 'SWITCHBOARD_CLAUDE': D + '/fakebin/claude',
       'SWITCHBOARD_CLAUDE_APP': D + '/fakeapp/claude-code-sessions', 'SWITCHBOARD_REMOTE_PORT': '4497', 'SWITCHBOARD_REMOTE_LOOPBACK': '1',
       'SWITCHBOARD_REMOTE_SIMPLERO': 'http://127.0.0.1:8997', 'SWITCHBOARD_NO_SUMMARIES': '1', 'SWITCHBOARD_HISTORY_HOME': HERE + '/histhome',
       'SWITCHBOARD_HISTORY_DELAY': '2', 'SWITCHBOARD_AGENT_BIN': D + '/agentbin', 'SWITCHBOARD_AGENT_HOME': D + '/agenthome',
       'SWITCHBOARD_CLAUDE_PROJECTS': HERE + '/projects', 'MallocNanoZone': '0',
       # A locked screen hides every window: Chrome then counts its pages as hidden and drops the
       # keys a page leaves (they never come back to Switchboard). Pages stay visible for the checks.
       'SWITCHBOARD_CEF_SWITCHES': 'disable-backgrounding-occluded-windows'}
def launch():
    if mainpid(): stop()
    sh(f"rm -rf '{DATA}' '{API}'; mkdir -p '{DATA}' '{HERE}/projects' '{HERE}/histhome'")
    if os.path.exists(D + '/qa-data/machines.json'): sh(f"cp '{D}/qa-data/machines.json' '{DATA}/'")
    subprocess.run(['open', '-g', '-j', '-n', '--stdout', HERE + '/stdout.log', '--stderr', HERE + '/stderr.log']
                   + sum((['--env', f'{k}={v}'] for k, v in ENV.items()), []) + [APP])
    wait(lambda: os.path.exists(API) and os.path.getsize(API) > 0, 30)
    wait(lambda: call('GET', '/sb/payload') is not None, 30)
    p = mainpid(); print('  launched GSQK, PID', p, flush=True); return p
def stop():
    p = mainpid()
    if not p or sh(f'ps -o comm= -p {p}') != EXE: return
    subprocess.run(['kill', p]); wait(lambda: not alive(p), 10)
    if alive(p): subprocess.run(['kill', '-9', p])
    for h in helpers(): subprocess.run(['kill', '-9', h])   # each checked: its path is this copy's
def payload(): return call('GET', '/sb/payload', t=120)
def byname(n): return next((s for s in payload()['s'] if s.get('n') == n and s.get('o')), None)
def session(n):
    if not byname(n):
        call('POST', '/sb/op', {'op': 'new', 'login': '~/.claude', 'cwd': D, 'prompt': 'hello', 'name': n, 'focus': False, 'select': False})
    return wait(lambda: byname(n), 30)
def B(sf, **kw): kw['id'] = sf; return call('POST', '/sb/browser', kw)
def cefst(sf): return call('POST', '/sb/cef', {'id': sf, 'act': 'state'})
def js(sf, code): return call('POST', '/sb/eval', {'pane': sf, 'js': code}).get('result')
def front(): subprocess.run(['open', '-b', BUNDLE]); time.sleep(0.6)   # the copy comes to the front (QA machine only)

# --nokey: the copy gets no key window (AppKit's own path for an app that is not in front: the
# menu, then the view with the keyboard; Chrome's view then sends every ⌘ key to the page).
NOKEY = '--nokey' in sys.argv
VIA = 'keypost' if '--via' in sys.argv and sys.argv[sys.argv.index('--via') + 1] == 'keypost' else 'app'
CODES = {}
def code(spec):
    """Key code and CGEventFlags for "cmd+c" on this machine's layout (keypost --char)."""
    if spec not in CODES:
        out = subprocess.run([KEYPOST, '--char', spec], capture_output=True, text=True).stdout.split()
        CODES[spec] = [int(out[0]), int(out[1], 16)]
    return CODES[spec]
def keys(*specs, pause=0.35):
    """Keys as typed. "text:abc" types each letter. Real CGEvents with --via keypost (the screen
    must be unlocked and the copy in front); else the copy's /sb/keypress puts the same events in
    its own event queue (they take the app's whole key path from there)."""
    flat = []
    for sp in specs:
        flat += list(sp[5:]) if sp.startswith('text:') else [sp]
    if VIA == 'keypost':
        r = subprocess.run([KEYPOST, mainpid()] + list(specs), capture_output=True, text=True)
        if r.returncode: print('  keypost:', r.stderr.strip())
    else:
        gap = 0.12
        call('POST', '/sb/keypress', {'window': SF.get('sf'), 'keys': [code(k) for k in flat], 'gap': gap})
        time.sleep(len(flat) * gap)
    time.sleep(pause)
def pbcopy(s):
    """The clipboard holds s, written by the copy itself: macOS asks before an app pastes what
    another app wrote (pbcopy here), unless a person pressed ⌘V."""
    call('POST', '/sb/keypress', {'pasteboard': s, 'keys': []})
def pbpaste(): return subprocess.run(['pbpaste'], capture_output=True, text=True).stdout
def keyboard(sf): return B(sf).get('keyboard')
def tab(sf): return B(sf)['tabs'][0]

# ---- Places: where the keyboard is before the key.
def click_el(sf, el):
    r = js(sf, f"const r=document.getElementById('{el}').getBoundingClientRect(); return [r.left + 5, r.top + r.height / 2]")
    B(sf, click=r); time.sleep(0.3)
def to_body(sf):
    click_el(sf, 'sel')
    js(sf, "document.activeElement && document.activeElement.blur(); getSelection().removeAllRanges(); return 1")
def to_field(sf, el, value='', caret=None):
    click_el(sf, el)
    js(sf, f"""const e=document.getElementById('{el}'); e.focus();
      if (e.isContentEditable) {{ e.textContent={json.dumps(value)}; const r=document.createRange(); r.selectNodeContents(e); r.collapse(false); getSelection().removeAllRanges(); getSelection().addRange(r); }}
      else {{ e.value={json.dumps(value)}; const c={json.dumps(caret)} ?? e.value.length; e.setSelectionRange(c, c); }} return 1""")
def to_address(sf):
    B(sf, key='l'); time.sleep(0.3)
def reset_log(sf): js(sf, "klog.length=0; events.length=0; return 1")
def field(sf, el): return js(sf, f"const e=document.getElementById('{el}'); return e.isContentEditable ? [e.innerHTML, getSelection().toString()] : [e.value, e.selectionStart, e.selectionEnd]")
def focused(sf): return js(sf, "return (document.activeElement && document.activeElement.id) || ''")
def logged(sf): return js(sf, "return [klog, events]")

FIELDS = [('input', 'f'), ('textarea', 't'), ('contenteditable', 'ce')]

def run_engine(engine, sf, only=None):
    E = engine
    def want(k): return only is None or any(o in k for o in only.split(','))
    # Same page, fresh, with the keyboard in it.
    js(sf, "location.reload(); return 1"); time.sleep(1.5)
    wait(lambda: js(sf, "return document.readyState") == 'complete' and js(sf, "return typeof klog") == 'object', 10)

    # ⌘ ⇧ ⌥ ⌃ pressed alone, in the page and in a field: FlagsChanged events. Asking one for its
    # characters threw, and the app ended (2026-12-01, b191). Then ⌘C still works.
    if want('mods'):
        mods = [[55, 0x100000], [56, 0x20000], [58, 0x80000], [59, 0x40000]]
        for place in ('page body', 'input'):
            to_body(sf) if place == 'page body' else to_field(sf, 'f', 'mods')
            call('POST', '/sb/keypress', {'window': SF.get('sf'), 'keys': mods, 'gap': 0.12}); time.sleep(1)
            check(E, '⌘ ⇧ ⌥ ⌃ alone', place, alive(mainpid()), 'the app ended')
        pbcopy('before'); to_field(sf, 'f', 'still here'); js(sf, "document.getElementById('f').select(); return 1")
        keys('cmd+c'); check(E, '⌘C after ⌘ alone', 'input', pbpaste() == 'still here', repr(pbpaste()))

    # ⌘C
    if want('cmd+c'):
        pbcopy('before')
        to_body(sf); js(sf, "const r=document.createRange(); r.selectNodeContents(document.getElementById('sel')); getSelection().removeAllRanges(); getSelection().addRange(r); return 1")
        keys('cmd+c'); check(E, '⌘C', 'page body', pbpaste() == 'Select this sentence please.', repr(pbpaste()))
        for place, el in FIELDS:
            pbcopy('before'); to_field(sf, el, 'copy me')
            js(sf, f"const e=document.getElementById('{el}'); if (e.isContentEditable) {{ const r=document.createRange(); r.selectNodeContents(e); getSelection().removeAllRanges(); getSelection().addRange(r); }} else e.select(); return 1")
            keys('cmd+c'); check(E, '⌘C', place, pbpaste() == 'copy me', repr(pbpaste()))
        pbcopy('before'); to_address(sf); keys('cmd+a', 'cmd+c')
        check(E, '⌘C', 'address bar', pbpaste().startswith('http://127.0.0.1'), repr(pbpaste()))
    # ⌘X
    if want('cmd+x'):
        for place, el in FIELDS:
            pbcopy('before'); to_field(sf, el, 'cut me')
            js(sf, f"const e=document.getElementById('{el}'); if (e.isContentEditable) {{ const r=document.createRange(); r.selectNodeContents(e); getSelection().removeAllRanges(); getSelection().addRange(r); }} else e.select(); return 1")
            keys('cmd+x'); v = field(sf, el)
            check(E, '⌘X', place, pbpaste() == 'cut me' and v[0] in ('', '<br>'), (repr(pbpaste()), v))
        pbcopy('before'); to_address(sf); keys('cmd+a', 'cmd+x'); t = pbpaste()
        check(E, '⌘X', 'address bar', t.startswith('http://127.0.0.1'), repr(t))
        keys('esc')   # the address comes back
    # ⌘V
    if want('cmd+v'):
        for place, el in FIELDS:
            pbcopy('PASTED'); to_field(sf, el, 'x'); keys('cmd+v'); v = field(sf, el)
            check(E, '⌘V', place, 'xPASTED' in v[0], v)
        pbcopy(U('other.html')); to_address(sf); keys('cmd+a', 'cmd+v', 'return'); time.sleep(1.5)
        u = tab(sf).get('url', '')
        check(E, '⌘V', 'address bar', u.endswith('/other.html'), u)
        js(sf, f"location.href={json.dumps(U('keys.html'))}; return 1"); time.sleep(1.5)
        wait(lambda: js(sf, "return typeof klog") == 'object', 10)
    # ⇧⌥⌘V: paste as plain text (rich text on the clipboard: copied from the page's bold text).
    if want('shift+opt+cmd+v'):
        to_body(sf); js(sf, "const r=document.createRange(); r.selectNodeContents(document.getElementById('rich')); getSelection().removeAllRanges(); getSelection().addRange(r); return 1")
        keys('cmd+c')
        rich = sh("osascript -e 'clipboard info' 2>/dev/null")
        to_field(sf, 'ce', ''); keys('shift+opt+cmd+v'); v = field(sf, 'ce')
        check(E, '⇧⌥⌘V', 'contenteditable', 'Bold' in v[0] and '<b' not in v[0], (v, 'clipboard: ' + rich[:80]))
        to_field(sf, 'ce', ''); keys('cmd+v'); v = field(sf, 'ce')
        print('  (⌘V of the same rich text in the editable part:', v, ')')
        to_field(sf, 'f', ''); keys('shift+opt+cmd+v'); v = field(sf, 'f')
        check(E, '⇧⌥⌘V', 'input', 'Bold' in v[0], v)
    # ⌘A
    if want('cmd+a'):
        to_body(sf); keys('cmd+a'); s = js(sf, "return getSelection().toString()")
        check(E, '⌘A', 'page body', 'Select this sentence' in (s or '') and 'Bold' in (s or ''), repr((s or '')[:60]))
        for place, el in FIELDS:
            to_field(sf, el, 'all of it', 0); keys('cmd+a'); v = field(sf, el)
            ok = (v[1] == 'all of it') if place == 'contenteditable' else (v[1] == 0 and v[2] == 9)
            check(E, '⌘A', place, ok, v)
        to_address(sf); keys('right', 'cmd+a', 'cmd+c')
        check(E, '⌘A', 'address bar', pbpaste().startswith('http://127.0.0.1'), repr(pbpaste()))
        keys('esc')
    # ⌘Z ⇧⌘Z
    if want('cmd+z'):
        for place, el in FIELDS:
            to_field(sf, el, ''); keys('text:abc'); v0 = field(sf, el)
            keys('cmd+z'); v1 = field(sf, el)
            keys('shift+cmd+z'); v2 = field(sf, el)
            undone = 'abc' in v0[0] and 'abc' not in v1[0]
            check(E, '⌘Z', place, undone, (v0[0], v1[0]))
            check(E, '⇧⌘Z', place, undone and 'abc' in v2[0], (v1[0], v2[0]))
        pbcopy('before'); to_address(sf); keys('cmd+a', 'text:zzz', 'cmd+a', 'cmd+c'); typed = pbpaste()
        keys('cmd+z', 'cmd+a', 'cmd+c'); undone = pbpaste()
        check(E, '⌘Z', 'address bar', typed == 'zzz' and undone.startswith('http://127.0.0.1'), (typed, undone))
        keys('esc')
    # Text editing keys in the fields (input and text area; the editable part like the text area).
    if want('edit'):
        moves = [('opt+left', 'hello world foo', 15, 12, 12), ('opt+right', 'hello world foo', 0, 5, 5),
                 ('cmd+left', 'hello world foo', 15, 0, 0), ('cmd+right', 'hello world foo', 0, 15, 15),
                 ('shift+opt+left', 'hello world foo', 15, 12, 15), ('shift+cmd+left', 'hello world foo', 15, 0, 15),
                 ('shift+cmd+right', 'hello world foo', 0, 0, 15), ('shift+opt+right', 'hello world foo', 0, 0, 5)]
        for place, el in FIELDS[:2]:
            for spec, val, caret, s, e in moves:
                to_field(sf, el, val, caret); reset_log(sf); keys(spec); v = field(sf, el)
                check(E, spec, place, v[1] == s and v[2] == e and v[0] == val, v)
            to_field(sf, el, 'hello world foo'); keys('opt+delete'); v = field(sf, el)
            check(E, 'opt+delete', place, v[0] == 'hello world ', v)
            to_field(sf, el, 'hello world foo'); keys('cmd+delete'); v = field(sf, el)
            check(E, 'cmd+delete', place, v[0] == '', v)
        val = 'line one\nline two\nline three'
        for spec, caret, s, e in [('cmd+up', 14, 0, 0), ('cmd+down', 3, len(val), len(val)), ('shift+cmd+up', 14, 0, 14), ('shift+cmd+down', 3, 3, len(val))]:
            to_field(sf, 't', val, caret); keys(spec); v = field(sf, 't')
            check(E, spec, 'textarea', v[1] == s and v[2] == e, v)
        to_field(sf, 'ce', 'hello world foo'); keys('opt+left', 'shift+opt+left'); v = field(sf, 'ce')
        check(E, 'opt+left, shift+opt+left', 'contenteditable', v[1] == 'world ', v)
        to_address(sf); keys('cmd+left', 'shift+opt+right', 'cmd+c')
        check(E, 'cmd+left, shift+opt+right', 'address bar', pbpaste() == 'http', repr(pbpaste()))
        keys('esc')
    # Tab ⇧Tab, Return in a form, Escape
    if want('tab'):
        to_field(sf, 'f', ''); keys('tab'); a = focused(sf); keys('shift+tab'); b = focused(sf)
        check(E, 'Tab', 'input', a == 't', a)
        check(E, '⇧Tab', 'textarea', b == 'f', b)
    if want('return'):
        to_field(sf, 'ff', 'x'); reset_log(sf); keys('return'); l = logged(sf)
        check(E, 'Return', 'form field', 'submit' in l[1], l)
    if want('esc'):
        to_field(sf, 'f', ''); reset_log(sf); keys('esc'); l = logged(sf)
        check(E, 'Escape', 'input', any(k['k'] == 'Escape' for k in l[0]), l[0])
        to_body(sf); reset_log(sf); keys('esc'); l = logged(sf)
        check(E, 'Escape', 'page body', any(k['k'] == 'Escape' for k in l[0]), l[0])
    # The page's own keys
    if want('app'):
        for spec, ev in [('cmd+k', 'app:k'), ('cmd+s', 'app:s'), ('cmd+return', 'app:Enter')]:
            for place, prep in [('page body', lambda: to_body(sf)), ('input', lambda: to_field(sf, 'f', ''))]:
                prep(); reset_log(sf); keys(spec); l = logged(sf)
                check(E, spec + ' (page key)', place, ev in l[1], l)
    # ⌘F, ⌘L
    if want('cmd+f'):
        to_body(sf); keys('cmd+f'); t = tab(sf)
        check(E, '⌘F', 'page body', t.get('finding') is True, (t.get('finding'), keyboard(sf)))
        keys('esc'); time.sleep(0.3)
        to_field(sf, 'f', ''); keys('cmd+f'); t = tab(sf)
        check(E, '⌘F', 'input', t.get('finding') is True, (t.get('finding'), keyboard(sf)))
        keys('esc'); time.sleep(0.3)
    if want('cmd+l'):
        for place, prep in [('page body', lambda: to_body(sf)), ('input', lambda: to_field(sf, 'f', ''))]:
            prep(); keys('cmd+l'); k = keyboard(sf)
            check(E, '⌘L', place, k == 'address', k)
            keys('esc')
    # ⌘R ⇧⌘R
    if want('cmd+r'):
        for spec, label in [('cmd+r', '⌘R'), ('shift+cmd+r', '⇧⌘R')]:
            for place, prep in [('page body', lambda: to_body(sf)), ('input', lambda: to_field(sf, 'f', ''))]:
                prep(); a = js(sf, "return load_id"); keys(spec, pause=1.5)
                b = wait(lambda: (x := js(sf, "return window.load_id")) and x != a and x, 6)
                check(E, label, place, bool(b) and b != a, (a, b))
    # Zoom
    if want('zoom'):
        to_body(sf)
        for spec, label, test in [('cmd+=', '⌘=', lambda z: z > 1), ('cmd++', '⌘+', lambda z: z > 1.15), ('cmd+0', '⌘0', lambda z: abs(z - 1) < 0.01),
                                  ('cmd+-', '⌘-', lambda z: z < 1), ('cmd+0', '⌘0', lambda z: abs(z - 1) < 0.01)]:
            keys(spec); z = tab(sf).get('zoom')
            check(E, label, 'page body', test(z), z)
        to_field(sf, 'f', ''); keys('cmd+='); z = tab(sf).get('zoom'); keys('cmd+0')
        check(E, '⌘=', 'input', z > 1, z)
    # DevTools
    if want('devtools'):
        to_body(sf); keys('opt+cmd+i', pause=2.5); a = tab(sf).get('devtools')
        front_ok(sf); to_body(sf); keys('opt+cmd+i', pause=1.5); b = tab(sf).get('devtools')
        check(E, '⌥⌘I', 'page body', a is True, a)
        check(E, '⌥⌘I again (closes)', 'page body', a is True and b is False, (a, b))
        if b: call('POST', '/sb/cef', {'id': sf, 'act': 'closedevtools'}); time.sleep(1)
    # Keys while the page has the keyboard: the browser's, then the page, then Switchboard's
    if want('route'): route(E, sf)
    # Switchboard's keys while the page has the keyboard
    if want('sb'):
        for place, prep in [('page body', lambda: to_body(sf)), ('input', lambda: to_field(sf, 'f', ''))]:
            prep(); n = len(B(sf)['tabs']); keys('cmd+t', pause=1); n2 = len(B(sf)['tabs'])
            check(E, '⌘T (new tab)', place, n2 == n + 1, (n, n2))
            keys('cmd+w', pause=1); n3 = len(B(sf)['tabs'])
            check(E, '⌘W (close tab)', place, n2 == n + 1 and n3 == n, (n, n2, n3))
            # ⌘[ ⌘]: the page has them first; the page leaves them, so the session goes back.
            prep(); reset_log(sf); sw = app_keys(); keys('cmd+[', pause=1.2); l = logged(sf); went = bool(did_key(sw, '⌘['))
            check(E, '⌘[ (page first, then session back)', place, any(k['k'] == '[' for k in l[0]) and went, (l[0], went))
            front_ok(sf)

def app_keys():
    """The Switchboard keys the copy did (SessionsStore.appKeysDone), newest last."""
    return call('POST', '/sb/keypress', {'keys': []}).get('app_keys', [])
def did_key(before, name):
    """Switchboard did that key since `before` (app_keys() then)."""
    return app_keys()[len(before):].count(name)
def sidebar(js_code): return call('POST', '/sb/eval', {'js': js_code}).get('result')
def cols(): return sidebar("return typeof cols !== 'undefined' ? cols : null")
def shown(): return sh(f"defaults read {BUNDLE} sessions.sidebar.visible 2>/dev/null") != '0'
def conv(k): return call('POST', '/sb/convview', {'k': k}).get('on', [])

def route(E, sf):
    """Keys while a page has the keyboard: browser keys first, then the page, then Switchboard
    (Calvin, 2026-12-04: "Control-G inside the browser should work inside the browser, and then if
    the browser doesn't catch it, then you can handle it from there."). Then the same keys in the
    terminal, as before."""
    K = byname('qk-keys')['k']
    def took(combo): return 'took:' + combo in (logged(sf) or [[], []])[1]
    def seen(key, ctrl=False, meta=False): return any(k['k'].lower() == key and k['c'] == ctrl and k['m'] == meta for k in logged(sf)[0])
    def page_with(take):
        front_ok(sf); js(sf, f"window.take = {json.dumps(take)}; return 1"); to_body(sf); reset_log(sf)
    sidebar("Sessions.setCols(2); return 1"); time.sleep(0.3)
    for mode in ('takes', 'leaves'):
        take = lambda c: [c] if mode == 'takes' else []
        # ⌃G: Simplero's search key on its pages; Switchboard's sidebar search when the page leaves it.
        page_with(take('ctrl+g'))
        if E == 'chrome': call('POST', '/sb/cef', {'id': sf, 'act': 'events'})   # empty the key log
        keys('ctrl+g', pause=0.4)
        kb = wait(lambda: keyboard(sf) if mode == 'takes' or keyboard(sf) == 'sidebar page' else None, 2.5) or keyboard(sf)
        ck = [e for e in call('POST', '/sb/cef', {'id': sf, 'act': 'events'}).get('events', []) if 'sb.key' in str(e)] if E == 'chrome' else ''
        if mode == 'takes': check(E, '⌃G page takes it: page only', 'page body', took('ctrl+g') and kb == 'browser', (logged(sf), kb, ck))
        else: check(E, '⌃G page leaves it: sidebar search', 'page body', seen('g', ctrl=True) and (kb == 'sidebar page' or any(e['params'].get('did') == 'switchboard' for e in ck)), (logged(sf)[0], kb, ck))
        # ⌘J: Conversation | Terminal.
        before = conv(K); page_with(take('cmd+j')); keys('cmd+j', pause=0.8); after = conv(K)
        if mode == 'takes': check(E, '⌘J page takes it: page only', 'page body', took('cmd+j') and before == after, (logged(sf), before, after))
        else: check(E, '⌘J page leaves it: conversation view', 'page body', seen('j', meta=True) and before != after, (logged(sf)[0], before, after))
        if before != after: call('POST', '/sb/convview', {'k': K, 'on': False}); time.sleep(0.8)
        # ⌘S: the sidebar.
        s0 = shown(); page_with(take('cmd+s')); keys('cmd+s', pause=0.8); s1 = shown()
        if mode == 'takes': check(E, '⌘S page takes it: page only', 'page body', took('cmd+s') and s0 == s1, (logged(sf), s0, s1))
        else: check(E, '⌘S page leaves it: sidebar hides', 'page body', seen('s', meta=True) and s0 != s1, (logged(sf)[0], s0, s1))
        if s0 != s1: page_with([]); keys('cmd+s', pause=0.8)
        # ⌘1: the sidebar's columns.
        c0 = cols(); page_with(take('cmd+1')); keys('cmd+1', pause=0.8); c1 = cols()
        if mode == 'takes': check(E, '⌘1 page takes it: page only', 'page body', took('cmd+1') and c0 == c1 == 2, (logged(sf), c0, c1))
        else: check(E, '⌘1 page leaves it: one column', 'page body', seen('1', meta=True) and c0 == 2 and c1 == 1, (logged(sf)[0], c0, c1))
        sidebar("Sessions.setCols(2); return 1"); time.sleep(0.3)
        # ⌘↑: stays the page's (no session switch), taken or not.
        page_with(take('cmd+arrowup')); sw = app_keys(); keys('cmd+up', pause=1.2); n = did_key(sw, '⌘\uf700')
        check(E, f'⌘↑ page {mode} it: no session switch', 'page body', not n, n)
    # Browser keys stay the browser's, even when the page would take them.
    page_with(['cmd+l', 'cmd+t', 'cmd+w']); keys('cmd+l', pause=0.6); kb = keyboard(sf)
    check(E, '⌘L the browser\'s (page wants it)', 'page body', not seen('l', meta=True) and kb == 'address', (logged(sf), kb))
    page_with(['cmd+l', 'cmd+t', 'cmd+w']); n = len(B(sf)['tabs']); keys('cmd+t', pause=1); n2 = len(B(sf)['tabs'])
    check(E, '⌘T the browser\'s (page wants it)', 'page body', n2 == n + 1, (n, n2))
    B(sf, act='closetab'); time.sleep(0.8)
    check(E, '⌘T never reached the page', 'page body', not seen('t', meta=True), logged(sf))
    # ⌘W in a second keys page that wants it: the tab closes all the same.
    B(sf, open=[U('keys.html?w')]); wait(lambda: js(sf, "return location.search === '?w' && typeof klog") == 'object', 20)
    page_with(['cmd+l', 'cmd+t', 'cmd+w']); n = len(B(sf)['tabs']); keys('cmd+w', pause=1); t = B(sf)['tabs']
    check(E, '⌘W the browser\'s (page wants it)', 'page body', len(t) == n - 1 and not any('?w' in x['url'] for x in t), (n, [x['url'] for x in t]))
    B(sf, act='front', tab=0); time.sleep(0.5)
    js(sf, "window.take = null; return 1")

def route_terminal(sf):
    """Switchboard's keys in the terminal: as before (no page involved)."""
    K = byname('qk-keys')['k']
    E = 'terminal'
    def to_term(): front_ok(sf); call('POST', '/focus', {'id': sf}); time.sleep(0.4)
    sidebar("Sessions.setCols(2); return 1"); time.sleep(0.3)
    to_term(); kb0 = keyboard(sf); keys('ctrl+g', pause=0.4); kb = wait(lambda: keyboard(sf) == 'sidebar page' and 'sidebar page', 2.5) or keyboard(sf)
    check(E, '⌃G sidebar search', kb0, kb == 'sidebar page', (kb0, kb))
    to_term(); before = conv(K); keys('cmd+j', pause=0.8); after = conv(K)
    check(E, '⌘J conversation view', 'terminal', before != after, (before, after))
    if before != after: call('POST', '/sb/convview', {'k': K, 'on': False}); time.sleep(0.8)
    to_term(); s0 = shown(); keys('cmd+s', pause=0.8); s1 = shown(); keys('cmd+s', pause=0.8); s2 = shown()
    check(E, '⌘S sidebar hides, shows', 'terminal', s0 != s1 and s2 == s0, (s0, s1, s2))
    to_term(); c0 = cols(); keys('cmd+1', pause=0.8); c1 = cols(); sidebar("Sessions.setCols(2); return 1")
    check(E, '⌘1 one column', 'terminal', c0 == 2 and c1 == 1, (c0, c1))
    to_term(); sw = app_keys(); keys('cmd+up', pause=1.2); n = did_key(sw, '⌘\uf700')
    check(E, '⌘↑ previous session', 'terminal', bool(n), n)
    front_ok(sf)

def front_ok(sf):
    """After a session key: the test session comes back to the front with its page."""
    call('POST', '/focus', {'id': sf}); time.sleep(0.5)
    call('POST', '/sb/keypress', {'window': sf, 'keys': [], 'activate': not NOKEY})

def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    only = sys.argv[sys.argv.index('--only') + 1] if '--only' in sys.argv else None
    for opt in ('--only', '--app', '--via'):
        if opt in sys.argv and sys.argv[sys.argv.index(opt) + 1] in args: args.remove(sys.argv[sys.argv.index(opt) + 1])
    engines = [a for a in args if a in ('chrome', 'safari')] or ['chrome', 'safari']
    launch()
    other = session('qk-other')['sf']
    sf = session('qk-keys')['sf']
    SF['sf'] = sf
    call('POST', '/focus', {'id': other}); time.sleep(0.8)
    call('POST', '/focus', {'id': sf}); time.sleep(0.8)   # history: other, then keys (⌘[ goes back to other)
    if VIA == 'keypost': front()
    call('POST', '/focus', {'id': sf}); time.sleep(0.5)
    r = call('POST', '/sb/keypress', {'window': sf, 'keys': [], 'activate': not NOKEY})
    print('  app state:', {k: r.get(k) for k in ('active', 'key_window', 'main_window')}, flush=True)
    print('  Edit menu:', r.get('edit_menu'), flush=True)
    B(sf, open=[U('keys.html')])
    wait(lambda: js(sf, "return typeof klog") == 'object', 30)
    print('  engine:', tab(sf).get('engine'), 'keyboard:', keyboard(sf), flush=True)
    for e in engines:
        if tab(sf).get('engine') != e:
            B(sf, act='engine'); time.sleep(2.5)
            wait(lambda: js(sf, "return typeof klog") == 'object', 20)
        print(f'--- {e}: engine is', tab(sf).get('engine'), flush=True)
        run_engine(e, sf, only)
    if only is None or 'route' in only: route_terminal(sf)
    # An app menu key the page leaves (⌘M: Window › Minimize). Last: the window stays down after it
    # on a locked screen (no key reaches a window in the Dock).
    e = engines[-1]
    if only is None or 'menu' in only:
        to_body(sf); n = len(cefst(sf).get('windows', [])); keys('cmd+m', pause=1.5); n2 = len(cefst(sf).get('windows', []))
        check(e, '⌘M (app menu: Minimize)', 'page body', n2 < n, (n, n2))

if __name__ == '__main__':
  try:
    main()
  finally:
    stop()
    print('\nRESULTS')
    for (e, k, p), v in results.items(): print(f'  {e:7} {k:42} {p:16} {v}')
    print('FAILS:', len(fails), fails or 'none')
