# The Chrome engine's own checks on the M4 (launch-cef.sh first; it prints the PID).
#   cefqa.py call GET|POST path [json]   one API call to the GSQC copy
#   cefqa.py state                        /sb/cef state of the tab in front
#   cefqa.py mem PID ENGINE               memory: no tab, then the 3 test pages one by one
#   cefqa.py loop PID ENGINE              the main thread while a heavy page loads; terminal typing
#   cefqa.py checks PID                   (chrome) scroll, typing, sidebar, menu, modal, DevTools, emulation, styles, crash
#   cefqa.py ext                          (chrome, launched with the 1Password folder) does the extension load
# Pictures go to /tmp/cefqa-*.png.
import os, sys, json, time, base64, subprocess, threading, http.server, socketserver, urllib.request
D = os.path.expanduser("~/switchboard-qa")
C = f"{D}/cefqa"

def api(): return json.load(open(f"{C}/api.json"))

def call(m, p, b=None, t=60):
    a = api()
    r = urllib.request.Request(f"http://127.0.0.1:{a['port']}{p}", method=m,
                               data=json.dumps(b).encode() if b is not None else None,
                               headers={"x-token": a["token"], "content-type": "application/json"})
    return json.load(urllib.request.urlopen(r, timeout=t))

def payload(): return call("GET", "/sb/payload", t=120)
def byname(n): return next((s for s in payload()["s"] if s.get("n") == n and s.get("o")), None)

def wait(f, n):
    end = time.time() + n
    while time.time() < end:
        try:
            v = f()
            if v: return v
        except Exception:
            pass
        time.sleep(0.1)
    return None

results = []
def check(name, ok, extra=""):
    line = ("PASS " if ok else "FAIL ") + name + (" · " + str(extra) if extra != "" else "")
    print(line, flush=True); results.append(line)

NAME = "cef-qa"
_sf = None
def sid():
    global _sf
    if _sf: return _sf
    s = byname(NAME)
    if not s:
        print(call("POST", "/sb/op", {"op": "new", "login": "~/.claude", "cwd": "~/switchboard-qa", "prompt": "hello",
                                      "name": NAME, "focus": True, "select": True})["message"])
        s = wait(lambda: byname(NAME), 30)
    _sf = s["sf"]
    call("POST", "/focus", {"id": _sf})
    return _sf

def B(**kw): kw["id"] = sid(); return call("POST", "/sb/browser", kw)
def bstate(): return call("GET", f"/sb/browser?id={sid()}")
def cef(t=60, **kw): kw["id"] = sid(); return call("POST", "/sb/cef", kw, t=t)
def js(code, t=30):
    r = cef(act="eval", js=code, t=t)
    return (r.get("result") or {}).get("result", {}).get("value"), r

def save(name, b64):
    p = f"/tmp/cefqa-{name}.png"; open(p, "wb").write(base64.b64decode(b64)); print("  picture:", p); return p
def shot(name):
    r = cef(act="shot")
    return save(name, r["result"]["data"]) if r.get("ok") else print(r)
def windowshot(name):
    r = cef(act="windowshot", t=90)
    return save(name, r["png"]) if r.get("png") else print({k: v for k, v in r.items() if k != "png"})

def front_loaded(title_part=None, n=40):
    def done():
        st = bstate(); t = next((x for x in st["tabs"] if x.get("front")), st["tabs"][-1] if st["tabs"] else None)
        if not t or t.get("loading") or not t.get("title"): return None
        if title_part and title_part.lower() not in t["title"].lower(): return None
        return t
    return wait(done, n)

def mem(pid):
    out = subprocess.run([f"{D}/memtool", str(pid)], capture_output=True, text=True).stdout
    lines = out.strip().split("\n")
    tot = lines[-1]
    rss = float(tot.split("rss=")[1].split()[0]); fp = float(tot.split("footprint=")[1])
    procs = [l for l in lines[:-1]]
    return rss, fp, procs

# Test pages, served from here.
PORT = 8767
WEB = f"{C}/web"; os.makedirs(WEB, exist_ok=True)
open(f"{WEB}/admin.html", "w").write("""<!doctype html><meta charset='utf-8'><meta name='viewport' content='width=device-width'><title>Products · admin</title>
<style>body{font:15px -apple-system,system-ui;margin:0;background:#f6f7f9;color:#1d2330}
header{display:flex;justify-content:space-between;padding:14px 16px;background:#fff;border-bottom:1px solid #e3e6ea}
.row{display:flex;justify-content:space-between;padding:14px 16px;border-bottom:1px solid #eef0f3;background:#fff}
@media (hover: none){ body{ --hn: yes } } @media (pointer: coarse){ body{ --pc: yes } }</style>
<header><h1 style='font-size:20px;margin:0'>Products</h1><input id='q' placeholder='Search'></header>
""" + "".join(f"<div class='row'><span>Probe course product {i}</span><small>${i*10}</small></div>" for i in range(1, 201)) + """
<script>window.L=[];for(const k of ['touchstart','touchend','pointerdown','click','contextmenu'])document.addEventListener(k,e=>L.push(k+(e.pointerType?':'+e.pointerType:'')),true);</script>""")
open(f"{WEB}/modern.html", "w").write("""<!doctype html><meta charset='utf-8'><title>Modern CSS</title>
<style>
@layer base, ui;
@layer base { :root { color-scheme: light; --brand: oklch(62% 0.19 260); font-family: system-ui; } body { margin: 0; background: #f5f6fa; } }
@layer ui {
  .wrap { display: grid; grid-template-columns: repeat(3, 1fr); gap: 16px; padding: 24px; }
  .card { container-type: inline-size; background: white; border-radius: 14px; padding: 16px; box-shadow: 0 1px 2px rgb(0 0 0 / .08), 0 8px 24px rgb(0 0 0 / .06);
    & h2 { margin: 0 0 8px; font-size: 18px; color: var(--brand); }
    &:has(.hot) { outline: 3px solid color-mix(in oklch, var(--brand), white 40%); } }
  @container (min-width: 200px) { .meta { display: flex; gap: 8px; } }
  .sub { display: grid; grid-template-rows: subgrid; grid-row: span 3; }
  .pill { padding: 2px 10px; border-radius: 999px; background: color-mix(in srgb, var(--brand) 15%, white); color: var(--brand); font-weight: 600; }
  .hot { background: linear-gradient(in oklch 90deg, oklch(70% 0.2 30), oklch(70% 0.2 300)); color: white; }
  h1 { text-wrap: balance; margin: 24px 24px 0; font-size: clamp(22px, 3vw, 34px); }
  .glass { margin: 0 24px; padding: 14px 18px; border-radius: 12px; backdrop-filter: blur(8px); background: rgb(255 255 255 / .6); border: 1px solid rgb(0 0 0 / .06); }
  .anchor { anchor-name: --a; } .tip { position: absolute; position-anchor: --a; top: anchor(bottom); left: anchor(left); background: #222; color: #fff; padding: 4px 8px; border-radius: 6px; font-size: 12px; }
}
</style>
<h1>Modern CSS: layers, nesting, :has(), container queries, subgrid, oklch, color-mix</h1>
<p class='glass'><span class='anchor pill'>anchor</span> <span class='tip'>anchor positioning</span>&nbsp;</p>
<div class='wrap'>
 <div class='card'><h2>Nesting</h2><div class='meta'><span class='pill'>@layer</span><span class='pill'>&amp;</span></div><p>Cards use CSS nesting.</p></div>
 <div class='card'><h2>:has()</h2><div class='meta'><span class='pill hot'>hot</span></div><p>This card has an outline from :has(.hot).</p></div>
 <div class='card'><h2>Container</h2><div class='meta'><span class='pill'>cq</span><span class='pill'>oklch</span></div><p>Flex row from a container query.</p></div>
</div>
<script>document.title = 'Modern CSS ' + [CSS.supports('selector(:has(a))'), CSS.supports('container-type: inline-size'), CSS.supports('anchor-name: --a'), CSS.supports('color: oklch(50% 0.1 10)')].join(',');</script>""")

class H(http.server.SimpleHTTPRequestHandler):
    extensions_map = {**http.server.SimpleHTTPRequestHandler.extensions_map, ".html": "text/html; charset=utf-8"}
    def __init__(s, *a, **k): super().__init__(*a, directory=WEB, **k)
    def log_message(s, *a): pass
class TS(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True; allow_reuse_address = True
def serve():
    try: TS(("127.0.0.1", PORT), H).serve_forever()
    except OSError: pass
threading.Thread(target=serve, daemon=True).start()
ADMIN = f"http://127.0.0.1:{PORT}/admin.html"
MODERN = f"http://127.0.0.1:{PORT}/modern.html"
DOC = "https://doc.simplero.me/ZsxCY16rMitbk6DF8MEVLQrr"
HEAVY = "https://www.theverge.com/"
GITHUB = "https://github.com/ghostty-org/ghostty"

def setup():
    sid()
    B(act="closeall"); time.sleep(0.5)

def open_and_time(url, title_part=None):
    t0 = time.time()
    B(open=[url])
    time.sleep(1)
    t = front_loaded(title_part, 60)
    return time.time() - t0, t

def run_mem(pid, engine):
    setup()
    time.sleep(5)
    rows = []
    r, f, p = mem(pid); rows.append(("no tab", r, f, len(p)))
    for label, url, part in (("admin page (local)", ADMIN, "Products"), ("Simplero Doc", DOC, None), ("The Verge", HEAVY, "Verge")):
        dt, t = open_and_time(url, part)
        time.sleep(8)
        r, f, p = mem(pid)
        rows.append((f"+ {label} (loaded in {dt:.1f}s)", r, f, len(p)))
    print(f"MEMORY {engine}")
    for label, r, f, n in rows: print(f"  {label:42s} rss {r:7.0f} MB  footprint {f:7.0f} MB  processes {n}")
    print("  processes now:"); print("\n".join("   " + l for l in mem(pid)[2]))
    return rows

def term_typing(token):
    t0 = time.time()
    call("POST", "/input", {"id": sid(), "text": token, "enter": True})
    got = wait(lambda: token in call("GET", f"/text?id={sid()}&lines=40")["text"], 15)
    return (time.time() - t0) if got else None

def run_loop(pid, engine):
    setup()
    B(open=[ADMIN]); front_loaded("Products"); time.sleep(2)
    # The main thread: how long a small API call waits (the API runs on the main queue) while a heavy page loads.
    lat = []; stop = time.time() + 10
    B(open=[HEAVY])
    while time.time() < stop:
        t0 = time.time(); call("GET", f"/sb/browser?id={sid()}"); lat.append((time.time() - t0) * 1000); time.sleep(0.05)
    lat.sort()
    print(f"LOOP {engine}: API latency during a heavy load: n={len(lat)} median {lat[len(lat)//2]:.0f} ms, p95 {lat[int(len(lat)*.95)]:.0f} ms, max {lat[-1]:.0f} ms")
    t = term_typing(f"typing-{engine}-{int(time.time())}")
    print(f"LOOP {engine}: terminal typing round trip (input → text on screen): {t and round(t*1000)} ms")
    side = call("POST", "/sb/eval", {"js": "return document.title + ' | rows ' + document.querySelectorAll('*').length"})
    print(f"LOOP {engine}: sidebar answers: {side}")

def run_checks(pid):
    try: _run_checks(pid)
    finally: print("\n".join(results))

def _run_checks(pid):
    setup()
    cef(act="winsize", size=[1500, 950])
    # Start: first tab of a fresh app (CefInitialize + browser + first load).
    dt, t = open_and_time(ADMIN, "Products")
    st = cef(act="state")
    check("first Chrome tab loads", bool(t) and st.get("started"), f"{dt:.2f}s to title; CefInitialize {st.get('start_seconds',0)*1000:.0f} ms; browser made after {st.get('created_after',-1)*1000:.0f} ms; first load done after {st.get('first_load_after',-1)*1000:.0f} ms")
    dt2, t2 = open_and_time(MODERN, "Modern")
    st2 = cef(act="state")
    check("second Chrome tab loads", bool(t2), f"{dt2:.2f}s to title; browser after {st2.get('created_after',-1)*1000:.0f} ms; first load {st2.get('first_load_after',-1)*1000:.0f} ms")
    # Rendering: modern CSS with its styles.
    check("modern CSS features supported (has, container, anchor, oklch)", "true,true,true,true" in st2.get("title", ""), st2.get("title"))
    B(act="bigger"); time.sleep(1.5)
    shot("modern"); windowshot("window-modern")
    # Back / forward / reload through the toolbar's code.
    B(act="front", tab=0); time.sleep(0.5)
    B(open=[GITHUB]); front_loaded("ghostty", 40); time.sleep(2)
    shot("github"); windowshot("window-github")
    B(act="smaller"); time.sleep(1)
    # Back, forward, reload: the toolbar's code, in one tab.
    B(act="closeall"); time.sleep(0.5)
    B(open=[ADMIN]); front_loaded("Products")
    B(open=[]); 
    st0 = bstate()
    cef(act="devtools", method="Page.navigate", params={"url": MODERN}); time.sleep(2)
    s1 = cef(act="state")
    cef(act="back"); time.sleep(1.5); s2 = cef(act="state")
    cef(act="forward"); time.sleep(1.5); s3 = cef(act="state")
    js("window.__mark = 1"); cef(act="reload"); time.sleep(1.5); mark, _ = js("String(window.__mark)")
    tb = bstate()["tabs"]
    check("back, forward, reload (toolbar) and the address follow the page", "admin" in s2.get("url", "") and "modern" in s3.get("url", "") and mark == "undefined" and s1.get("back"),
          f"after navigate: {s1.get('url')} back={s1.get('back')}; back → {s2.get('url')} forward={s2.get('forward')}; forward → {s3.get('url')}; reload cleared the page: {mark == 'undefined'}; tab row: {[(x['title'], x['url']) for x in tb]}")
    # Scroll: a wheel event through the window.
    B(open=[ADMIN]); front_loaded("Products"); time.sleep(1)
    r = cef(act="scroll", at=[300, 400], dy=-600, via="view"); time.sleep(1.0)
    y, _ = js("window.scrollY")
    check("scroll wheel reaches the Chrome page", (y or 0) > 0, f"scrollY {y}, hit view {r.get('hit')}")
    # Typing in the page: click the search field, type.
    js("window.scrollTo(0,0); document.getElementById('q').getBoundingClientRect().toJSON()")
    rect, _ = js("JSON.stringify(document.getElementById('q').getBoundingClientRect())")
    q = json.loads(rect) if rect else {"x": 1000, "y": 20, "width": 100, "height": 20}
    cef(act="click", at=[q["x"] + 10, q["y"] + q["height"] / 2], via="view"); time.sleep(0.6)
    r = cef(act="type", text="hello", via="view"); time.sleep(0.6)
    v, _ = js("document.getElementById('q').value + ' | focus ' + (document.activeElement && document.activeElement.id) + ' | events ' + L.join(',')")
    check("click and typing reach the page", v and v.startswith("hello"), f"{v}; responder {r.get('responder')}")
    # Terminal typing while a Chrome page is open (and loading).
    B(open=[HEAVY])
    t = term_typing(f"typing-chrome-{int(time.time())}")
    check("terminal typing works while a Chrome page loads", t is not None, f"{t and round(t*1000)} ms round trip")
    front_loaded("Verge", 40)
    # Sidebar.
    side = call("POST", "/sb/eval", {"js": "return document.title"})
    check("sidebar (WebKit) still answers", "result" in side, side)
    # A context menu (Chromium runs its own menu loop).
    B(act="front", tab=0); time.sleep(0.5)
    js("window.scrollTo(0, 0)")
    cef(act="rightclick", at=[200, 300], via="view"); time.sleep(1.5)
    t0 = time.time()
    try: call("GET", f"/sb/browser?id={sid()}", t=10); api_ok = time.time() - t0
    except Exception as e: api_ok = None
    # The page's own work (a DevTools call) while the menu is open: answers only after it closes?
    t0 = time.time()
    holder = {}
    def during():
        try: holder["v"] = js("1+1", t=20)[0]; holder["t"] = time.time() - t0
        except Exception as x: holder["e"] = str(x)
    th = threading.Thread(target=during); th.start()
    time.sleep(3)
    pending = "v" not in holder
    e = cef(act="escape"); time.sleep(0.5); th.join(25)
    v2, _ = js("2+2", t=10)
    ctx_events, _ = js("L.filter(x => x.startsWith('contextmenu')).length", t=10)
    check("context menu: Switchboard keeps working while it is open; closing it works", api_ok is not None and v2 == 4 and e.get("menu"),
          f"menu items {e.get('menu')}; API answered in {api_ok and round(api_ok*1000)} ms during the menu; a page call made during the menu was still waiting after 3 s: {pending}, answered after {holder.get('t') and round(holder['t'],1)} s (when the menu closed); contextmenu events in the page {ctx_events}; after close {v2}")
    # A modal dialog (NSAlert).
    cef(act="alert"); time.sleep(1)
    m = call("POST", "/sb/modal", {})
    v, _ = js("3+3", t=10)
    t = term_typing(f"modal-{int(time.time())}")
    m2 = call("POST", "/sb/modal", {"press": "OK"}); time.sleep(0.8)
    m3 = call("POST", "/sb/modal", {})
    check("modal dialog: opens, the page and the API keep working, OK closes it", m.get("open") and v == 6 and not m3.get("open"),
          f"modal open {m.get('open')}; page eval during modal {v}; terminal typing during modal {t and round(t*1000)} ms; after OK open={m3.get('open')}")
    # DevTools window.
    cef(act="showdevtools"); time.sleep(3)
    st = cef(act="state")
    check("DevTools window opens", st.get("bits", 0) & 2 != 0, f"bits {st.get('bits')}; app windows {st.get('windows')}")
    cef(act="closedevtools"); time.sleep(1)
    # Device emulation through the DevTools protocol.
    UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    rs = [cef(act="devtools", method="Emulation.setDeviceMetricsOverride", params={"width": 393, "height": 852, "deviceScaleFactor": 3, "mobile": True}),
          cef(act="devtools", method="Emulation.setUserAgentOverride", params={"userAgent": UA, "platform": "iPhone"}),
          cef(act="devtools", method="Emulation.setTouchEmulationEnabled", params={"enabled": True, "maxTouchPoints": 5}),
          cef(act="devtools", method="Emulation.setEmitTouchEventsForMouse", params={"enabled": True, "configuration": "mobile"})]
    cef(act="devtools", method="Page.reload", params={}); time.sleep(2.5)
    v, _ = js("JSON.stringify({w: innerWidth, h: innerHeight, dpr: devicePixelRatio, ua: navigator.userAgent.slice(13, 40), touch: 'ontouchstart' in window, mtp: navigator.maxTouchPoints, hoverNone: matchMedia('(hover: none)').matches, coarse: matchMedia('(pointer: coarse)').matches})")
    # A click on the page while touch emulation is on: Chromium turns it into touch events.
    js("L.length = 0")
    cef(act="click", at=[100, 200], via="view"); time.sleep(0.8)
    ev, _ = js("L.join(',')")
    e = json.loads(v) if v else {}
    check("device emulation (393 wide, iPhone UA, touch, hover none, pointer coarse)",
          e.get("w") == 393 and "iPhone" in e.get("ua", "") and e.get("touch") and e.get("hoverNone") and e.get("coarse") and all(x.get("ok") for x in rs),
          f"{v}; a mouse click on the page gave: {ev}")
    shot("phone-emulation")
    for m_, p_ in (("Emulation.clearDeviceMetricsOverride", {}), ("Emulation.setTouchEmulationEnabled", {"enabled": False}), ("Emulation.setEmitTouchEventsForMouse", {"enabled": False})):
        cef(act="devtools", method=m_, params=p_)
    # Renderer crash 1: the page's renderer crashes (chrome://crash in the front tab).
    B(act="front", tab=0); time.sleep(0.5)
    url0 = cef(act="state").get("url")
    cef(act="crash"); time.sleep(3)
    alive = subprocess.run(["kill", "-0", str(pid)]).returncode == 0
    st = cef(act="state")
    check("chrome://crash: the renderer crashes, Switchboard keeps running, CEF says so", alive and bool(st.get("crashes")), f"app alive {alive}; CEF told: {st.get('crashes')}")
    cef(act="devtools", method="Page.navigate", params={"url": url0}) if False else None
    B(open=[ADMIN]); time.sleep(3)
    v, _ = js("document.title", t=15)
    check("a new page loads after the crash", bool(v), v)
    # Renderer crash 2: kill a renderer process (one checked PID).
    before = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
    rend = [p for p in before if "--type=renderer" in subprocess.run(["ps", "-o", "command=", "-p", p], capture_output=True, text=True).stdout]
    if rend:
        victim = rend[-1]
        subprocess.run(["kill", "-9", victim]); time.sleep(2)
        alive = subprocess.run(["kill", "-0", str(pid)]).returncode == 0
        st = cef(act="state")
        crashes = []
        for tabi in range(len(bstate()["tabs"])):
            B(act="front", tab=tabi); time.sleep(0.3); crashes += cef(act="state").get("crashes", [])
        check("a renderer crash leaves Switchboard running", alive, f"killed renderer PID {victim} of {len(rend)}; app alive {alive}; CEF told: {crashes}")
        # Reload brings the page back.
        for tabi in range(len(bstate()["tabs"])):
            B(act="front", tab=tabi); time.sleep(0.3)
            if cef(act="state").get("crashes"): break
        cef(act="reload"); time.sleep(3)
        v, _ = js("document.title", t=15)
        check("the crashed page loads again after Reload", bool(v), v)
    else:
        check("a renderer crash leaves Switchboard running", False, f"no renderer found among {before}")

def run_ext():
    setup()
    port = os.environ.get("DEBUG_PORT", "9339")
    try: targets = json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/json/list", timeout=5))
    except Exception as e: targets = [{"error": str(e)}]
    ext = [t for t in targets if "chrome-extension://" in json.dumps(t)]
    print("1PASSWORD targets:", json.dumps(ext, indent=1)[:1500])
    print("all targets:", [(t.get("type"), t.get("url", "")[:80]) for t in targets])
    B(open=["https://github.com/login"]); front_loaded("Sign in", 40); time.sleep(4)
    cef(act="events")
    cef(act="devtools", method="Runtime.enable", params={}); time.sleep(1.5)
    evs = cef(act="events").get("events", [])
    ctxs = [(e["params"]["context"].get("origin"), e["params"]["context"].get("name"), (e["params"]["context"].get("auxData") or {}).get("type"))
            for e in evs if isinstance(e, dict) and e.get("method") == "Runtime.executionContextCreated"]
    print("1PASSWORD execution contexts on github.com/login:", ctxs)
    ext_id = next((c[0].split("/")[2] for c in ctxs if c[0] and c[0].startswith("chrome-extension://")), "none")
    print("extension id:", ext_id)
    v, _ = js("JSON.stringify({tags: [...new Set([...document.querySelectorAll('*')].map(e => e.tagName.toLowerCase()).filter(t => t.includes('1password') || t.includes('onepassword')))], attrs: document.querySelectorAll('[data-com-onepassword-filled],[data-1p-ignore]').length})")
    print("1PASSWORD in the page:", v)
    shot("1password-github-login"); windowshot("window-1password-github-login")
    for u in ("chrome://extensions", f"chrome-extension://{ext_id}/popup/index.html"):
        cef(act="load", url=u); time.sleep(4)
        st = cef(act="state")
        print("OPEN", u, "→", st.get("url"), "|", st.get("title"), "| errors", st.get("errors"))
        shot("ext-" + ("extensions" if "extensions" in u else "popup"))
    B(open=["https://chromewebstore.google.com/detail/1password-%E2%80%93-password-mana/aeblfdkhhhdcdjpifhhbdiojplfjncoa"]); time.sleep(8)
    v, _ = js("JSON.stringify({title: document.title, webstorePrivate: typeof (window.chrome && chrome.webstorePrivate), management: typeof (window.chrome && chrome.management), buttons: [...document.querySelectorAll('button')].map(b => b.innerText.trim()).filter(Boolean).slice(0, 12)})")
    print("WEB STORE page:", v)
    shot("webstore")
    # Add to Chrome: a real click on the button.
    r, _ = js("(() => { const b = [...document.querySelectorAll('button')].find(b => b.innerText.trim() === 'Add to Chrome'); if (!b) return ''; b.scrollIntoView({block: 'center'}); return 'ok'; })()")
    if r:
        time.sleep(1)
        r, _ = js("JSON.stringify([...document.querySelectorAll('button')].find(b => b.innerText.trim() === 'Add to Chrome').getBoundingClientRect())")
        b = json.loads(r)
        cef(act="click", at=[b["x"] + b["width"] / 2, b["y"] + b["height"] / 2], via="view"); time.sleep(5)
        st = cef(act="state")
        v, _ = js("JSON.stringify({buttons: [...document.querySelectorAll('button')].map(b => b.innerText.trim()).filter(Boolean).slice(0, 12), dialogs: [...document.querySelectorAll('[role=dialog],[role=alertdialog]')].map(d => d.innerText.slice(0, 200))})")
        print("ADD TO CHROME clicked: app windows", st.get("windows"), "modal", st.get("modal"), "| page now:", v)
        shot("webstore-after-add")
    print(open(os.path.expanduser("~/switchboard-qa/cefqa/data/cef/cef.log")).read()[-2500:])

def run_final(pid):
    """Step 2 checks the browserqa run does not cover: our own context menu (CEF keeps working),
    real window input on a visible window, DevTools, quit."""
    setup()
    open(f"{WEB}/links.html", "w").write("<!doctype html><meta charset=utf-8><title>Links</title><body style='font:16px system-ui;padding:30px'>"
        "<p><a id=a href='/admin.html'>A link to the admin page</a></p><p><input id=q placeholder='Type here'></p><div style='height:3000px'></div>")
    B(open=[f"http://127.0.0.1:{PORT}/links.html"]); time.sleep(1); front_loaded("Links")
    rect = json.loads(js("JSON.stringify(document.getElementById('a').getBoundingClientRect())")[0])
    n = len(bstate()["tabs"])
    cef(act="rightclick", at=[rect["x"] + 20, rect["y"] + rect["height"] / 2], via="view"); time.sleep(1.2)
    t0 = time.time(); v, _ = js("6*7", t=10); dt = time.time() - t0
    st = cef(act="menu_pick", title="Open Link in New Tab"); time.sleep(2)
    check("our context menu: Chrome keeps working while it is open", v == 42 and dt < 2, f"a page call during the menu answered in {dt*1000:.0f} ms")
    check("our context menu: its items, and Open Link in New Tab opens a tab", "Open Link in New Tab" in st.get("items", []) and len(bstate()["tabs"]) == n + 1,
          f"items {st.get('items')}; tabs {n} → {len(bstate()['tabs'])}")
    B(act="closetab"); B(act="front", tab=0); time.sleep(0.5)
    # A visible window: the app comes to the front on the M4 (unattended), events go through the window.
    call("POST", "/sb/framecheck", {"activate": True, "set": [0, 0, 1600, 1000]}); time.sleep(2)
    f = cef(act="focus")
    check("visible window: the window is key and on screen", f.get("key_window") and f.get("window_visible"), {k: f.get(k) for k in ("key_window", "app_active", "window_visible", "occlusion_visible")})
    js("window.scrollTo(0,0); 1")
    r = cef(act="scroll", at=[200, 300], dy=-500); time.sleep(1)
    y, _ = js("scrollY")
    check("visible window: a scroll wheel event through the window scrolls the Chrome page", (y or 0) > 0, f"scrollY {y}, hit {r.get('hit')}")
    js("window.scrollTo(0,0); 1"); time.sleep(0.3)
    q = json.loads(js("JSON.stringify(document.getElementById('q').getBoundingClientRect())")[0])
    cef(act="click", at=[q["x"] + 10, q["y"] + q["height"] / 2]); time.sleep(0.8)
    r = cef(act="type", text="hello"); time.sleep(0.8)
    v, _ = js("document.getElementById('q').value + ' | ' + (document.activeElement && document.activeElement.id)")
    check("visible window: a click and typing through the window reach the Chrome page", v and v.startswith("hello"), v)
    windowshot("window-visible")
    # DevTools.
    cef(act="showdevtools"); time.sleep(3)
    st = cef(act="state")
    check("DevTools window opens", st.get("bits", 0) & 2 != 0, [w for w in st.get("windows", []) if "DevTools" in w])
    cef(act="closedevtools"); time.sleep(1)
    print("\n".join(results))

if __name__ == "__main__":
    a = sys.argv[1:]
    if a[0] == "closetab":
        # Closing a Chrome tab must not close the window (CEF's DoClose); its browser ends.
        sid(); B(act="closeall"); time.sleep(0.5)
        B(open=[ADMIN]); time.sleep(1); front_loaded("Products"); B(open=[MODERN]); time.sleep(1); front_loaded("Modern")
        s0 = cef(act="state"); w0 = s0["all_windows"]; n0 = len(bstate()["tabs"])
        B(act="closetab"); time.sleep(2)
        st = cef(act="state"); n1 = len(bstate()["tabs"])
        print(f"CLOSE TAB: tabs {n0} → {n1}; Chrome browsers {s0['browsers']} → {st['browsers']}; app windows {w0} → {st['all_windows']}; session still answers: {bool(call('GET', f'/sb/browser?id={sid()}'))}")
    elif a[0] == "quit":
        pid = int(a[1]); t0 = time.time()
        cef(act="quit")
        while time.time() - t0 < 30 and subprocess.run(["kill", "-0", str(pid)], capture_output=True).returncode == 0: time.sleep(0.1)
        gone = subprocess.run(["kill", "-0", str(pid)], capture_output=True).returncode != 0
        time.sleep(2)
        left = subprocess.run(["pgrep", "-f", "GSQC.app/Contents/Frameworks"], capture_output=True, text=True).stdout.split()
        print(f"QUIT: app exited {gone} after {time.time() - t0 - 2:.1f}s; CEF helper processes left: {len(left)}")
        print(open(f"{C}/data/cef/shutdown.log").read().strip().split("\n")[-1] if os.path.exists(f"{C}/data/cef/shutdown.log") else "no shutdown.log")
    elif a[0] == "call": print(json.dumps(call(a[1], a[2], json.loads(a[3]) if len(a) > 3 else None), indent=1)[:4000])
    elif a[0] == "state": print(json.dumps(cef(act="state"), indent=1))
    elif a[0] == "mem": run_mem(int(a[1]), a[2])
    elif a[0] == "loop": run_loop(int(a[1]), a[2])
    elif a[0] == "checks": run_checks(int(a[1]))
    elif a[0] == "ext": run_ext()
    elif a[0] == "final": run_final(int(a[1]))
