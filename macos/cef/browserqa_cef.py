# browserqa.py for the Chrome engine QA copy (GSQC.app, launch-cef.sh): its own API file and data folder.
# The browser in each session, on the M4 QA copy (launch.sh first).
#   browserqa.py start    a fake Claude session "browser-qa" (and "browser-qa-2" for the switch check),
#                         and a small web server with two test pages
#   browserqa.py tabs     2 web tabs + 1 Doc tab: order, Doc on the right, target=_blank and
#                         window.open open tabs, close tab, reopen it, tabs stay across a session switch
#   browserqa.py note     the note: switchboard-open URL --note from a terminal of the session,
#                         your part, switchboard-note prints both; a small note left of the page, dragged over it
#   browserqa.py keys     ⌘L ⌘\ ⌘J ⌘T ⌘W ⌘⇧T (by the typed character), and that ⌘T ⌘W stay
#                         Ghostty's while the terminal has the keyboard
#   browserqa.py links    sign-in pages go to the normal browser; other links open as tabs
#   browserqa.py shots    pictures, light and dark: beside the terminal (2 web + 1 Doc + note in its
#                         note left of the page), the note over the page, the note folded, Bigger, Pop out
#   browserqa.py review   each tab's note comes from the session's "Review:" line under its link (a
#                         fake conversation): two links, two notes; a link without one, no note; a Review
#                         line written after the link opened; switchboard-open --note wins
#   browserqa.py system   your own browser (the test copy notes "system <url>" and opens nothing):
#                         ⌘⇧-click on a link in the terminal (⌘-click still opens a tab), ⌘⇧O and the
#                         "Open in browser" button for the tab in front, ⌘⇧-click on a link in a page
#   browserqa.py phone    Phone (⌘⇧M): the page 393 wide with the iPhone user agent (read in the page), off
#                         again, per tab, a new tab from a phone tab is one too, kept in browser.json;
#                         pictures of phone mode (light, dark, Bigger)
#   browserqa.py outside  only dev pages and Docs open here: github.com from the terminal, switchboard-open,
#                         a click on another site's link → your own browser; a redirect stays
#   browserqa.py loading  the progress, the tab's spinner, "Waiting for …" at the bottom left (pictures)
#   browserqa.py styles   a stylesheet that fails or comes back empty after load: logged, repaired; -999 not
#                         logged; Copy page report
#   browserqa.py recover  a server that does not answer, then does: the panel, then the page; an empty
#                         page; a crash loads again; which slot server a page would start
#   browserqa.py hide     ⌘B hides and shows the browser (tabs stay); the panel's Browser (N tabs)
#                         button; ⌘L and a new link show it; hidden is saved; ⌘B with no tabs opens it
#                         (as ⌘L); ⌘B with In this session (⌘I) over it shows it
#   browserqa.py board    ⌘⇧B opens the Board and closes it again (real key events, the app's whole key
#                         path); ⌘B while the Board is open closes it and shows the browser
#   browserqa.py browserkeys  ⌘R ⌘⇧R ⌘. esc, ⌘← ⌘→, ⌘+ ⌘− ⌘0 (kept per tab), ⌘⇧← ⌘⇧→ ⌃⇥ ⌃⇧⇥ tabs;
#                         ⌘[ ⌘] (sessions), ⌘⇧] (Ghostty) and ⌘1 stay theirs
#   browserqa.py notefix  the note goes with the browser, ✕ and drag after hide/show, Bigger, Pop out;
#                         dragged by its title bar over the terminal and the sidebar; it stays in the window
#   browserqa.py bigwidth the browser's left edge is a 12-point handle (normal and Bigger): hover, drag,
#                         saved; Bigger has no rail and goes up to the whole window
#   browserqa.py widthsafter  after a restart (launch.sh): both widths came back
#   browserqa.py touch    Phone: touch mark, tap → touch events then click, drag scrolls and selects nothing,
#                         (hover: none) in CSS and JS, no :hover from the mouse; desktop again when off
#   browserqa.py notesend ⌘↩ in your part of the note: one message to the session (page, note, your text),
#                         the part clears, the Sent line; a session that does not run keeps the text
#   browserqa.py saved    the tabs and note are in browser.json (they come back after a restart)
#   browserqa.py all      every step
# Pictures go to /tmp/cefbqa-*.png.
import os,sys,json,time,base64,threading,http.server,socketserver,urllib.request
D=os.path.expanduser("~/switchboard-qa")
# The QA copy's data folder (QA_DATA: a folder of its own, when the shared one is too big to test with).
C=f"{D}/cefqa"
DATA=os.environ.get("QA_DATA",f"{C}/data")
api=json.load(open(f"{C}/api.json"))
def call(m,p,b=None,t=60):
    r=urllib.request.Request(f"http://127.0.0.1:{api['port']}{p}",method=m,data=json.dumps(b).encode() if b is not None else None,headers={"x-token":api["token"],"content-type":"application/json"})
    return json.load(urllib.request.urlopen(r,timeout=t))
def payload(): return call("GET","/sb/payload",t=180)   # the QA copy has thousands of test sessions
def ent(k): return next((s for s in payload()["s"] if s["k"]==k),None)
def byname(n): return next((s for s in payload()["s"] if s.get("n")==n and s.get("o")),None)
def wait(f,n):
    for _ in range(n*2):
        try:
            v=f()
            if v: return v
        except Exception: pass
        time.sleep(0.5)
    return None
def text(sf,n=30): return call("GET",f"/text?id={sf}&lines={n}")["text"]
fails=[]
def check(name,ok,extra=""):
    print(("PASS " if ok else "FAIL ")+name+(" · "+str(extra) if extra else ""),flush=True)
    if not ok: fails.append(name)

# Test pages, served from this script.
PORT=8769
WEB=f"{D}/browserqa-web"; os.makedirs(WEB,exist_ok=True)
open(f"{WEB}/p1.html","w").write("""<!doctype html><meta charset="utf-8"><title>Edit price · simplero</title>
<body style="font:15px -apple-system;padding:30px;background:#eef0f4"><h1>Edit price</h1>
<p><a id="blank" href="p3.html" target="_blank">Open the preview in a new tab</a></p>
<p><button id="pop" onclick="window.open('p4.html')">window.open</button></p>
<p><a id="out" href="https://example.com/">A page on another site</a> · <a id="redir" href="/redir">A redirect to another site</a></p>
<p>The amount: <input value="99.00"></p></body>""")
open(f"{WEB}/p2.html","w").write("<!doctype html><meta charset='utf-8'><title>Order form · Launch plan</title><body style='font:15px -apple-system;padding:30px'><h1>Order form</h1><p>Choose price</p></body>")
open(f"{WEB}/p3.html","w").write("<!doctype html><meta charset='utf-8'><title>Preview</title><body><h1>Preview (target=_blank)</h1></body>")
open(f"{WEB}/p4.html","w").write("<!doctype html><meta charset='utf-8'><title>Popup</title><body><h1>Popup (window.open)</h1></body>")
P1,P2=f"http://127.0.0.1:{PORT}/p1.html",f"http://127.0.0.1:{PORT}/p2.html"
DOC="https://doc.simplero.me/ZsxCY16rMitbk6DF8MEVLQrr"
# Test pages that do things: slow, empty, a redirect to another site, a stylesheet that fails or
# comes back empty once (FLAKY["next"]: "fail" or "empty").
FLAKY={"next":""}
open(f"{WEB}/p5.html","w").write("<!doctype html><meta charset='utf-8'><title>Styled</title><link rel='stylesheet' href='/flaky.css?v=1'><body><h1>Styled page</h1></body>")
GOOD_CSS=b"body{background:#d9f0e3} h1{color:#145a32} p{margin:4px}"
# A page that moves with history.pushState (as Turbo pages do): its links never load a new page.
TOUCH=("""<!doctype html><meta charset='utf-8'><meta name='viewport' content='width=device-width'><title>Products</title>
<style>
body{font:15px -apple-system,system-ui;margin:0;background:#f6f7f9;color:#1d2330}
header{display:flex;align-items:center;justify-content:space-between;padding:14px 16px;background:#fff;border-bottom:1px solid #e3e6ea}
h1{font-size:20px;margin:0}
#btn{font:inherit;font-weight:600;color:#fff;background:#3b6cf6;border:0;border-radius:8px;padding:8px 14px}
#hv{margin:12px 16px;padding:10px 12px;border-radius:8px;background:rgb(0,0,255);color:#fff;width:160px}
#hv:hover{background:rgb(255,0,0)}
#list{height:420px;overflow:auto;margin:0 16px;background:#fff;border:1px solid #e3e6ea;border-radius:10px}
.row{display:flex;justify-content:space-between;padding:14px 16px;border-bottom:1px solid #eef0f3}
.row small{color:#6b7280}
.row:hover{background:rgb(240,240,0)}
@media (hover: none){ body{ --hn: yes } }
@media (pointer: coarse){ body{ --pc: yes } }
@media (hover: hover){ body{ --hh: yes } }
@media (pointer: fine){ body{ --pf: yes } }
</style>
<header><h1>Products</h1><button id='btn'>New product</button></header>
<div id='hv'>Hover state</div>
<div id='list'>"""+"".join(f"<div class='row'><span>Probe course product {i}</span><small>${i*10}</small></div>" for i in range(1,61))+"""</div>
<script>
window.L=[]; window.clicks=0;
for (const k of ['touchstart','touchmove','touchend','pointerdown','pointerup','mousedown','mouseup','click','mouseover','mousemove','contextmenu'])
  document.addEventListener(k, e => {
    let s=k; if (e.touches) s+=':'+e.touches.length+'/'+e.changedTouches.length+'@'+Math.round(e.changedTouches[0].clientX);
    if (e.pointerType) s+=':'+e.pointerType;
    if ((k==='touchmove'||k==='mousemove') && L.length && L[L.length-1].startsWith(k)) return;
    L.push(s);
  }, true);
document.getElementById('btn').addEventListener('click', () => clicks++);
setTimeout(() => { const st=document.createElement('style'); st.textContent='@media (hover: none){ body{ --late: yes } } #hv:hover{outline:3px solid lime}'; document.head.appendChild(st); }, 300);
</script>""").encode()
SPA=b"""<!doctype html><meta charset='utf-8'><title>SPA</title><body style='font:15px -apple-system;padding:30px'>
<h1 id='h'>SPA</h1><p><a href='/spa/1' class='go'>one</a> <a href='/spa/2' class='go'>two</a> <a href='/spa/3' class='go'>three</a></p><div style='height:3000px'></div><p>end</p>
<script>
document.addEventListener('click', e => { const a = e.target.closest('a.go'); if (!a) return; e.preventDefault();
  history.pushState({p: a.pathname}, '', a.pathname); document.getElementById('h').textContent = 'SPA ' + a.pathname; document.title = 'SPA ' + a.pathname; });
addEventListener('popstate', e => { document.getElementById('h').textContent = 'SPA ' + location.pathname; document.title = 'SPA ' + location.pathname; });
</script></body>"""
class H(http.server.SimpleHTTPRequestHandler):
    # The pages say their charset: "Edit price · …" must not come out as "Â·".
    extensions_map={**http.server.SimpleHTTPRequestHandler.extensions_map,".html":"text/html; charset=utf-8"}
    def __init__(s,*a,**k): super().__init__(*a,directory=WEB,**k)
    def log_message(s,*a): pass
    def send(s,code,ctype,body,extra=None):
        s.send_response(code); s.send_header("Content-Type",ctype); s.send_header("Content-Length",str(len(body)))
        for k,v in (extra or {}).items(): s.send_header(k,v)
        s.end_headers(); s.wfile.write(body)
    def do_GET(s):
        path=s.path.split("?")[0]
        if path=="/slow.html":
            time.sleep(5); return s.send(200,"text/html; charset=utf-8",b"<!doctype html><title>Slow page</title><h1>Slow page</h1>")
        if path=="/empty.html": return s.send(200,"text/html; charset=utf-8",b"")
        if path.startswith("/spa"): return s.send(200,"text/html; charset=utf-8",SPA)
        if path=="/touch.html": return s.send(200,"text/html; charset=utf-8",TOUCH)
        if path=="/redir": return s.send(302,"text/html",b"",{"Location":"https://example.com/"})
        if path=="/flaky.css":
            mode=FLAKY["next"]
            if mode and "sb_refetch" not in s.path:
                FLAKY["next"]=""
                if mode=="fail": return s.send(500,"text/plain",b"no")
                if mode=="empty": return s.send(200,"text/css",b"")
            return s.send(200,"text/css",GOOD_CSS,{"Cache-Control":"no-store"})
        return super().do_GET()
class TS(socketserver.ThreadingMixIn,socketserver.TCPServer):
    daemon_threads=True; allow_reuse_address=True
def serve():
    try: TS(("127.0.0.1",PORT),H).serve_forever()
    except OSError: pass   # another run serves them already
threading.Thread(target=serve,daemon=True).start()

NAME,NAME2="browser-qa","browser-qa-2"
_sess={}
def sess(n=NAME):
    """The session's row, kept for 30 s (the session list is big and slow to read)."""
    c=_sess.get(n)
    if c and c[1] and time.time()-c[0]<30: return c[1]
    v=byname(n); _sess[n]=(time.time(),v); return v
def B(**kw):
    kw["id"]=sess()["sf"]
    return call("POST","/sb/browser",kw)
def state(): return call("GET",f"/sb/browser?id={sess()['sf']}")
def shot(name,popout=False):
    r=call("GET",f"/sb/browsershot?id={sess()['sf']}"+("&popout=1" if popout else ""))
    if "png" not in r: print(r); return False
    p=f"/tmp/cefbqa-{name}.png"; open(p,"wb").write(base64.b64decode(r["png"])); print("  picture:",p); return True
def front(): call("POST","/focus",{"id":sess()["sf"]}); time.sleep(0.8)

def start():
    for n in (NAME,NAME2):
        if not byname(n):
            print(call("POST","/sb/op",{"op":"new","login":"~/.claude","cwd":"~/switchboard-qa","prompt":"hello","name":n,"focus":False,"select":False})["message"])
    check("both sessions run",bool(wait(lambda: sess(NAME) and sess(NAME2),30)))
    check("test pages answer",urllib.request.urlopen(P1,timeout=5).status==200)
    front()
    B(act="closeall"); time.sleep(0.5)

def tabs():
    front()
    B(act="closeall")
    st=B(open=[P1,P2,DOC])
    t=st["tabs"]
    check("3 tabs open",len(t)==3,[x["title"] for x in t])
    check("web tabs left, the Doc right",[x["doc"] for x in t]==[False,False,True],[(x["url"],x["doc"]) for x in t])
    check("the browser is open beside the terminal",st["open"] and not st["big"] and st["page_window"]=="session",st["page_window"])
    st=wait(lambda: (lambda s: s if s["tabs"][0]["title"].startswith("Edit price") else None)(state()),15) or state()
    check("titles from the pages",st["tabs"][0]["title"].startswith("Edit price") and st["tabs"][1]["title"].startswith("Order form"),[x["title"] for x in st["tabs"]])
    B(act="front",tab=0); time.sleep(1.5)
    pane={"id":sess()["sf"]}
    def js(code): return call("POST","/sb/eval",{**pane,"pane":sess()["sf"],"js":code}).get("result")
    js("document.getElementById('blank').click(); return 1")
    st=wait(lambda: (lambda s: s if len(s["tabs"])==4 else None)(state()),10) or state()
    check("target=_blank opens a tab",len(st["tabs"])==4 and any("p3.html" in x["url"] for x in st["tabs"]),[x["url"] for x in st["tabs"]])
    B(act="front",tab=0); time.sleep(1)
    js("document.getElementById('pop').click(); return 1")
    st=wait(lambda: (lambda s: s if len(s["tabs"])==5 else None)(state()),10) or state()
    check("window.open opens a tab",len(st["tabs"])==5 and any("p4.html" in x["url"] for x in st["tabs"]),[x["url"] for x in st["tabs"]])
    i=next(n for n,x in enumerate(st["tabs"]) if "p4.html" in x["url"])
    st=B(act="closetab",tab=i)
    check("close tab",len(st["tabs"])==4 and not any("p4.html" in x["url"] for x in st["tabs"]))
    st=B(act="reopen")
    check("reopen the closed tab (⌘⇧T)",any("p4.html" in x["url"] for x in st["tabs"]),[x["url"] for x in st["tabs"]])
    i=next(n for n,x in enumerate(st["tabs"]) if "p4.html" in x["url"]); B(act="closetab",tab=i)
    i=next(n for n,x in enumerate(B()["tabs"]) if "p3.html" in x["url"]); B(act="closetab",tab=i)
    before=[x["url"] for x in state()["tabs"]]
    call("POST","/focus",{"id":sess(NAME2)["sf"]}); time.sleep(1)
    other=call("GET",f"/sb/browser?id={sess(NAME2)['sf']}")
    check("the other session has its own browser",[x["url"] for x in other.get("tabs",[])]!=before,other.get("tabs"))
    front()
    check("tabs come back with the session",[x["url"] for x in state()["tabs"]]==before,before)

def note():
    front()
    if not state()["open"]: B(open=[P1,P2,DOC])
    # A shell tab in the session, as Claude's Bash tool would run the helpers.
    sh=call("POST","/new",{"tab_of":sess()["sf"],"focus":False,"cwd":"/tmp"})["id"]; time.sleep(2)
    bin=f"{DATA}/bin"
    call("POST","/input",{"id":sh,"text":f"{bin}/switchboard-open '{P2}' --note 'I fixed switching to Advanced in the price dialog.\nSwitch from One payment to Advanced. The $99 and the dates should stay.'","enter":True})
    st=wait(lambda: (lambda s: s if "Advanced" in s["note"]["agent"] else None)(state()),10) or state()
    check("switchboard-open --note sets the session's part, its two lines as two bullets",st["note"]["agent"].startswith("• I fixed switching") and "\n• Switch from" in st["note"]["agent"],st["note"]["agent"])
    check("the note shows",st["note"]["shown"],st["note"])
    check("the same link again: no second tab",sum("p2.html" in x["url"] for x in st["tabs"])==1)
    B(you="Also try it with a EUR price. And the Order form tab: does the preview update?")
    out=f"/tmp/cefbqa-note.txt"
    if os.path.exists(out): os.remove(out)
    call("POST","/input",{"id":sh,"text":f"{bin}/switchboard-note > {out}","enter":True})
    got=wait(lambda: open(out).read() if os.path.exists(out) and os.path.getsize(out)>0 else None,10) or ""
    check("switchboard-note prints the session's part, then You:",got.startswith("• I fixed switching") and "\nYou:\nAlso try it with a EUR price" in got,got)
    call("POST","/close",{"id":sh})
    note_place()

# The note in window points: [x, y, width, height] from the bottom left. The page likewise.
def note_place(where="session"):
    B(act="noteplace"); time.sleep(0.8); st=state()
    nf,pf=st["note"]["frame"],st["page_frame"]
    check(f"{where}: the note shows at its first place",len(nf)==4,nf)
    if len(nf)<4: return
    check(f"{where}: about 260 points wide",abs(nf[2]-260)<=2,nf[2])
    if where=="session":
        check("first place: left of the page, so it does not cover it",nf[0]+nf[2]<=pf[0]+1,(nf,pf))
        check("first place: near the top of the page",abs((nf[1]+nf[3])-(pf[1]+pf[3]))<=40,(nf,pf))
    if where=="popout":
        check("first place in its own window: the top left corner",nf[0]<=20,nf)
    B(note_at=[24,24]); time.sleep(0.6); st=state(); nf=st["note"]["frame"]
    check(f"{where}: dragged onto the page, it lies over the page",nf and nf[0]>=pf[0] and nf[0]<pf[0]+pf[2],(nf,pf))
    check(f"{where}: the page keeps its width (the note takes no room)",st["page_frame"][2]==pf[2],(pf,st["page_frame"]))
    check(f"{where}: its place is kept",st["note"]["pos"]==[24,24],st["note"]["pos"])
    B(fold=True); time.sleep(0.6); h=state()["note"]["frame"]
    check(f"{where}: folded, only its top bar",h and h[3]<=34,h)
    B(fold=False); B(act="noteplace"); time.sleep(0.5)

def keys():
    front()
    if not state()["open"]: B(open=[P1,P2,DOC])
    n=len(state()["tabs"])
    r=B(key="t",give="terminal")
    check("⌘T with the terminal's keyboard is Ghostty's",r["key_handled"] is False and len(r["tabs"])==n,r["key_handled"])
    r=B(key="w",give="terminal")
    check("⌘W with the terminal's keyboard is Ghostty's",r["key_handled"] is False and len(r["tabs"])==n,r["key_handled"])
    r=B(key="l",give="terminal"); time.sleep(0.5); st=state()
    check("⌘L: the keyboard is in the address field",r["key_handled"] is True and st["keyboard"]=="address",st["keyboard"])
    r=B(key="t",give="page"); time.sleep(0.5); st=state()
    check("⌘T in the browser: a new tab, address field has the keyboard",r["key_handled"] is True and len(st["tabs"])==n+1 and st["keyboard"]=="address",(len(st["tabs"]),st["keyboard"]))
    r=B(key="w",give="address")
    check("⌘W in the browser closes the tab",r["key_handled"] is True and len(r["tabs"])==n,len(r["tabs"]))
    r=B(key="t",give="page",shift=True)
    check("⌘⇧T in the browser: nothing to reopen (a blank tab is not kept) or the last closed one",r["key_handled"] is True)
    if len(r["tabs"])>n: B(act="closetab")
    r=B(key="\\",give="page"); time.sleep(0.5)
    check("⌘\\ Bigger",r["key_handled"] is True and state()["big"])
    r=B(key="\\",give="page"); time.sleep(0.5)
    check("⌘\\ again Smaller",not state()["big"])
    B(act="noteplace"); r=B(key="j",give="page"); time.sleep(0.5); st=state()
    check("⌘J: the note shows with the keyboard in it",r["key_handled"] is True and st["note"]["shown"] and st["keyboard"]=="note",st["keyboard"])
    r=B(key="j"); time.sleep(0.3); st=state()
    check("⌘J again hides it",not st["note"]["shown"],st["note"]["shown"])
    B(act="noteplace")
    print("menu keys that clash (Ghostty):",[x for x in call("GET","/sb/menukeys")["items"] if "[⌘t]" in x.lower() or "[⌘w]" in x.lower()])

def links():
    front()
    for u,want in [("https://claude.ai/oauth/authorize?client_id=x&redirect_uri=http://localhost:5555/callback","browser"),
                   ("https://auth.openai.com/authorize?x=1","browser"),("https://accounts.google.com/o/oauth2/v2/auth","browser"),
                   ("https://github.com/login/device","browser"),("http://localhost:5555/callback?code=abc","browser"),
                   (P2,"tab"),(DOC,"tab"),("https://us.simplero.12.test/admin/notices","tab"),
                   ("https://us.simplero.internal:3093/admin","tab"),
                   ("https://github.com/simplero/x/pull/1","browser"),("https://example.com/page","browser")]:
        r=call("POST","/sb/openlink",{"url":u,"tty":"","dry":True})
        check(f"{want}: {u[:60]}",r["route"]==want,r["route"])

def shots():
    front()
    B(act="closeall"); B(open=[P1,P2,DOC]); B(act="front",tab=0)
    B(note="I fixed switching to Advanced in the price dialog.\n\nSwitch from One payment or Recurring to Advanced. The $99 and the dates should stay.\n\nThen clear the amount and switch again. You should get an error, and nothing should save.",
      you="Also try it with a EUR price. And the Order form tab: does the preview update?")
    B(act="noteplace")
    for look in ("dark","light"):
        call("POST","/sb/framecheck",{"appearance":look,"set":[0,0,1720,1080]}); time.sleep(2.5)
        check(f"{look}: beside the terminal, the note just left of the page",shot(f"beside-{look}"))
        B(note_at=[24,24]); time.sleep(1)
        check(f"{look}: the note dragged onto the page",shot(f"note-over-{look}"))
        B(act="noteplace"); B(fold=True); time.sleep(0.8)
        check(f"{look}: the note folded (its top bar)",shot(f"folded-{look}") and state()["note"]["frame"][3]<=34,state()["note"]["frame"])
        B(fold=False)
        B(act="bigger"); time.sleep(1.5)
        check(f"{look}: Bigger (rail, page, the note over the left edge)",state()["big"] and shot(f"bigger-{look}"))
        B(act="smaller"); time.sleep(0.5)
        st=B(act="popout"); time.sleep(2)
        check(f"{look}: Pop out in a window of its own",st["popped"] and state()["page_window"]=="popout" and shot(f"popout-{look}",popout=True),state()["page_window"])
        if look=="dark": note_place("popout")
        check(f"{look}: the session window without the browser",shot(f"popped-session-{look}"))
        st=B(act="popin"); time.sleep(1)
        check(f"{look}: Back into the session",not st["popped"] and state()["page_window"]=="session",state()["page_window"])
    call("POST","/sb/framecheck",{"appearance":""})

REV="99999999-aaaa-4bbb-8ccc-0000000000b1"
def review():
    cwd=f"{D}/browserqa-rev"; os.makedirs(cwd,exist_ok=True)
    pd=f"{C}/projects/"+cwd.replace("/","-"); os.makedirs(pd,exist_ok=True)
    tr=f"{pd}/{REV}.jsonl"
    P3=f"http://127.0.0.1:{PORT}/p3.html"; P4=f"http://127.0.0.1:{PORT}/p4.html"
    R1="The price dialog keeps the $99 when you switch to Advanced. Switch to Advanced and back: the amount stays."
    R2B=["Order form: new price at once","Preview: no reload","`EUR` price: same"]
    R2="\n".join("• "+b for b in R2B)
    R4="The popup opens in a tab of its own.\n• Close: its x\n• Esc: closes it too"
    # Compact JSON, as Claude Code writes it: the reader takes lines that start {"type":"assistant".
    def ai(text,n):
        return json.dumps(separators=(",",":"),obj={"type":"assistant","uuid":f"rev-{n}","sessionId":REV,"timestamp":time.strftime("%Y-%m-%dT%H:%M:%S.000Z",time.gmtime()),
                           "message":{"role":"assistant","content":[{"type":"text","text":text}]}})+"\n"
    open(tr,"w").write(json.dumps({"type":"user","cwd":cwd,"sessionId":REV,"message":{"role":"user","content":"hello"}},separators=(",",":"))+"\n"
        +ai(f"Done. Look at the price dialog:\n\n```\n{P1}?autologin_user=true\n```\nReview: {R1}",1)
        +ai(f"And the order form:\n\n```\n{P2}\n```\n**Review:**\n- {R2B[0]}\n* {R2B[1]}\n1. {R2B[2]}\nThat is all.\n\nAlso see {P3} (no review for it).",2))
    k="claude:"+REV
    if not (ent(k) or {}).get("o"):
        print(call("POST","/sb/op",{"op":"resume_id","id":REV,"login":"~/.claude","focus":False})["message"])
    e=wait(lambda: (lambda x: x if x and x.get("o") and x.get("sf") else None)(ent(k)),30)
    check("the session with the fake conversation runs",bool(e))
    if not e: return
    sf=e["sf"]
    def Bk(**kw): kw["id"]=sf; return call("POST","/sb/browser",kw)
    def st(): return call("GET",f"/sb/browser?id={sf}")
    call("POST","/check",{"id":sf,"do":"bring","how":"fixed"}); time.sleep(0.8)
    Bk(act="closeall")
    Bk(open=[P1+"?autologin_user=true",P2,P3])
    def tabnote(part):
        t=next((x for x in st()["tabs"] if part in x["url"]),None)
        return t and (t["note"],t["note_shown"])
    n2=wait(lambda: (lambda t: t if t and t[0] else None)(tabnote("p2.html")),12)
    check("tab 2: a Review with 3 bullets (- * 1.) is a note with those 3 bullets, the line after them left out",n2 and n2[0]==R2 and n2[1],n2)
    time.sleep(4)
    n1=tabnote("p1.html")
    check("tab 1: a one-sentence Review makes no note",n1==("",False),n1)
    n3=tabnote("p3.html")
    check("a link without a Review line: no note",n3==("",False),n3)
    for part,want in (("p1.html",""),("p2.html",R2),("p3.html","")):
        i=next(n for n,x in enumerate(st()["tabs"]) if part in x["url"])
        s2=Bk(act="front",tab=i)
        check(f"switching to {part} switches the note",s2["note"]["agent"]==want and s2["note"]["shown"]==bool(want),(s2["note"]["agent"][:40],s2["note"]["shown"]))
        if part=="p2.html":
            r=call("GET",f"/sb/browsershot?id={sf}")
            if "png" in r: open("/tmp/cefbqa-note-bullets.png","wb").write(base64.b64decode(r["png"])); print("  picture: /tmp/cefbqa-note-bullets.png")
            time.sleep(0.6); nf=st()["note"]["frame"]
            check("the bullet note is small (under 200 points tall)",len(nf)==4 and nf[3]<200,nf)
    # The Review line comes a few seconds after the link opened.
    Bk(open=[P4]); time.sleep(4)
    open(tr,"a").write(ai(f"The popup:\n{P4}\n> Review: The popup opens in a tab of its own.\n> - Close: its x\n> - Esc: closes it too",3))
    n4=wait(lambda: (lambda t: t if t and t[0] else None)(tabnote("p4.html")),20)
    check("a Review (a sentence, then bullets, in a quote) written after the link opened still fills its note",n4 and n4[0]==R4 and n4[1],n4)
    # switchboard-open --note wins over the Review line (no tty: the session in front gets it).
    call("POST","/focus",{"id":sf}); time.sleep(1)
    r=call("POST","/sb/openlink",{"url":P2,"tty":"","note":"Note from switchboard-open."})
    check("openlink with a note: a tab in this session",r["route"]=="tab",r)
    time.sleep(5)
    n2=tabnote("p2.html")
    check("switchboard-open --note wins over the Review line",n2 and n2[0]=="Note from switchboard-open.",n2)
    r=call("POST","/sb/openlink",{"url":P1+"?autologin_user=true","tty":"","note":"Save row: one line\nEmpty title: an error"})
    time.sleep(2); n1=tabnote("p1.html")
    check("switchboard-open --note shows even where the Review was one sentence; its lines are bullets",n1 and n1[0]=="• Save row: one line\n• Empty title: an error" and n1[1],n1)

def system():
    front()
    # A window wide enough for the terminal to show the link on one line (run on its own, the
    # window may still be small: then the link wraps and the click cannot find it).
    call("POST","/sb/framecheck",{"set":[0,0,1720,1080]}); time.sleep(1)
    B(act="closeall"); B(open=[P1]); time.sleep(1.5)
    sys_=lambda r: [x for x in r.get("opened",[]) if x.startswith("system ")]
    # 1. The terminal: a shell tab in the session shows a link.
    P5=f"http://127.0.0.1:{PORT}/p2.html?from=terminal"
    sh=call("POST","/new",{"tab_of":sess()["sf"],"focus":False,"cwd":"/tmp","input":f"clear; echo 'Look: {P5}'\n"})["id"]; time.sleep(2.5)
    n=len(state()["tabs"])
    r=call("POST","/sb/clickcheck",{"id":sh,"find":"127.0.0.1:8769/p2","mods":"command+shift"}); time.sleep(1)
    check("terminal ⌘⇧-click: your own browser",any(x=="system "+P5 for x in r.get("opened",[])),r.get("opened"))
    check("terminal ⌘⇧-click: no tab in the session's browser",len(state()["tabs"])==n,len(state()["tabs"]))
    r=call("POST","/sb/clickcheck",{"id":sh,"find":"127.0.0.1:8769/p2","mods":"command"}); time.sleep(1)
    check("terminal ⌘-click: still a tab in the session's browser",any(x.startswith("tab ") and "from=terminal" in x for x in r.get("opened",[]))
          and any("from=terminal" in x["url"] for x in state()["tabs"]),r.get("opened"))
    call("POST","/close",{"id":sh})
    B(act="front",tab=0); time.sleep(0.5)
    url=state()["tabs"][0]["url"]
    # 2. ⌘⇧O and the button, for the tab in front.
    r=B(reset_opened=True,key="o",shift=True,give="page")
    check("⌘⇧O: the tab in front in your own browser",r["key_handled"] is True and sys_(r)==["system "+url],(r["key_handled"],r.get("opened")))
    check("⌘⇧O: its tab stays",any(x["url"]==url for x in r["tabs"]))
    r=B(reset_opened=True,key="o",shift=True,give="terminal")
    check("⌘⇧O also while the terminal has the keyboard",r["key_handled"] is True and sys_(r)==["system "+url],(r["key_handled"],r.get("opened")))
    r=B(reset_opened=True,act="system")
    check("the Open in browser button: your own browser",sys_(r)==["system "+url],r.get("opened"))
    # 3. A real ⌘⇧-click with the mouse on a link inside the page (p1's link to p3). (A click
    # made in JavaScript does not tell WebKit which keys are held.)
    n=len(state()["tabs"]); B(reset_opened=True)
    xy=call("POST","/sb/eval",{"pane":sess()["sf"],"js":"const r=document.getElementById('blank').getBoundingClientRect(); return [r.left+r.width/2, r.top+r.height/2]"}).get("result")
    check("the link's place on the page",isinstance(xy,list) and len(xy)==2,xy)
    B(click=xy,mods="command+shift")
    r=wait(lambda: (lambda x: x if sys_(x) else None)(B()),8) or B()
    check("⌘⇧-click on a link in a page: your own browser",any(x.endswith("/p3.html") for x in sys_(r)),r.get("opened"))
    check("⌘⇧-click on a link in a page: no new tab",len(r["tabs"])==n,len(r["tabs"]))

def phone():
    front()
    B(act="closeall"); B(open=[P1,P2]); B(act="front",tab=0); time.sleep(2)
    def page(js): return call("POST","/sb/eval",{"pane":sess()["sf"],"js":js}).get("result")
    # Chrome's device emulation lays out a page without <meta name=viewport> 980 wide and scales it
    # down, as an iPhone does (p1.html has none); its screen is 393. Safari's Phone is 393 wide.
    look=lambda: page("return [/Chrome\\//.test(navigator.userAgent) || /iPhone/.test(navigator.userAgent) && devicePixelRatio==3 ? screen.width : window.innerWidth, navigator.userAgent]")
    w0,ua0=look()
    check("before: full width, the Mac user agent",w0>450 and "iPhone" not in ua0,(w0,ua0[:60]))
    B(act="phone")
    got=wait(lambda: (lambda x: x if x and x[0]==393 and "iPhone" in x[1] else None)(look()),15)
    check("Phone on: the page is 393 wide",bool(got) and got[0]==393,got and got[0])
    check("Phone on: the iPhone user agent",bool(got) and "iPhone" in got[1],got and got[1][:70])
    st=state()
    check("Phone is the tab's own (only the tab in front)",[x["phone"] for x in st["tabs"]]==[True,False],[x["phone"] for x in st["tabs"]])
    B(act="front",tab=1); time.sleep(1.5); w,ua=look()
    check("the other tab stays full width with the Mac user agent",w>450 and "iPhone" not in ua,(w,ua[:50]))
    B(act="front",tab=0); time.sleep(1.5)
    check("back on the phone tab: still 393",look()[0]==393)
    # A tab the phone tab opens is a phone tab too.
    page("document.getElementById('blank').click(); return 1")
    st=wait(lambda: (lambda x: x if len(x["tabs"])==3 else None)(state()),10) or state()
    t3=next((x for x in st["tabs"] if "p3.html" in x["url"]),None)
    check("a tab opened from a phone tab is a phone tab",t3 and t3["phone"],t3)
    if t3: B(act="closetab",tab=st["tabs"].index(t3))
    B(act="front",tab=0); time.sleep(1)
    time.sleep(1.5)
    p=f"{DATA}/browser.json"
    e=json.load(open(p)).get(state()["key"],{})
    check("browser.json keeps Phone with its tab",[t.get("ph",False) for t in e.get("tabs",[])][:2]==[True,False],[t.get("ph") for t in e.get("tabs",[])])
    # The note and Bigger with a phone tab; pictures.
    B(note="Check the price dialog on a phone: the amount and the dates fit on one line.",you="")
    B(act="noteplace")
    for lk in ("dark","light"):
        call("POST","/sb/framecheck",{"appearance":lk,"set":[0,0,1720,1080]}); time.sleep(2.5)
        check(f"{lk}: Phone beside the terminal, with the note",shot(f"phone-{lk}") and state()["note"]["shown"])
    B(act="bigger"); time.sleep(1.5)
    check("Bigger with a phone tab",state()["big"] and shot("phone-bigger-light") and look()[0]==393)
    B(act="smaller"); time.sleep(0.5)
    st=B(act="popout"); time.sleep(2)
    check("Pop out with a phone tab",st["popped"] and shot("phone-popout-light",popout=True) and look()[0]==393)
    B(act="popin"); time.sleep(1)
    call("POST","/sb/framecheck",{"appearance":""})
    # ⌘⇧M turns it off: full width and the Mac user agent again.
    r=B(key="m",shift=True,give="page")
    got=wait(lambda: (lambda x: x if x and x[0]>450 and "iPhone" not in x[1] else None)(look()),15)
    check("⌘⇧M turns Phone off: full width, the Mac user agent",r["key_handled"] is True and bool(got),(r["key_handled"],got and got[0]))

def pagejs(js): return call("POST","/sb/eval",{"pane":sess()["sf"],"js":js}).get("result")
def logged(): return B().get("log",[])

def outside():
    """Calvin's rule: only .test, .internal (and this Mac's localhost) and Docs open here."""
    front()
    B(act="closeall"); B(open=[P1]); time.sleep(2)
    # The terminal: ⌘-click on github.com goes to your own browser.
    GH="https://github.com/simplero/x/pull/1"
    sh=call("POST","/new",{"tab_of":sess()["sf"],"focus":False,"cwd":"/tmp","input":f"clear; echo 'PR {GH}'\n"})["id"]; time.sleep(2.5)
    n=len(state()["tabs"])
    r=call("POST","/sb/clickcheck",{"id":sh,"find":"github.com/simplero","mods":"command"}); time.sleep(1)
    check("terminal ⌘-click on github.com: your own browser",any(x=="system "+GH for x in r.get("opened",[])),r.get("opened"))
    check("terminal ⌘-click on github.com: no tab",len(state()["tabs"])==n)
    bin=f"{DATA}/bin"
    call("POST","/input",{"id":sh,"text":f"clear; {bin}/switchboard-open https://example.com/x","enter":True})
    said=wait(lambda: "opens in your own browser" in text(sh),10)
    check("switchboard-open with another site says it opens in your own browser",bool(said),text(sh,6)[-200:])
    call("POST","/close",{"id":sh})
    # A click in the page on a link to another site: your own browser, no tab.
    B(act="front",tab=0); time.sleep(0.5); n=len(state()["tabs"]); B(reset_opened=True)
    xy=pagejs("const r=document.getElementById('out').getBoundingClientRect(); return [r.left+r.width/2, r.top+r.height/2]")
    r=B(click=xy)
    r=wait(lambda: (lambda x: x if x.get("opened") else None)(B()),8) or B()
    check("a click on a link to another site: your own browser",any(x=="system https://example.com/" for x in r.get("opened",[])),r.get("opened"))
    check("…and the page stays",len(r["tabs"])==n and r["tabs"][0]["url"].startswith(P1),r["tabs"][0]["url"])
    # A redirect the page's server sends stays in the tab.
    B(reset_opened=True)
    pagejs("location.href='/redir'; return 1")
    st=wait(lambda: (lambda x: x if "example.com" in x["tabs"][0]["url"] else None)(state()),15) or state()
    check("a redirect from a dev page to another site stays in the tab","example.com" in st["tabs"][0]["url"] and not B().get("opened"),st["tabs"][0]["url"])

def loading():
    front()
    B(act="closeall"); B(open=[P1]); time.sleep(1.5)
    SLOW=f"http://127.0.0.1:{PORT}/slow.html"
    for lk in ("light","dark"):
        call("POST","/sb/framecheck",{"appearance":lk,"set":[0,0,1720,1080]}); time.sleep(1.5)
        pagejs(f"location.href='{SLOW}?{lk}'; return 1"); time.sleep(1.5)
        t=state()["tabs"][0]
        check(f"{lk}: while it loads: loading, the bar's progress, the line 'Waiting for 127.0.0.1…'",
              t["loading"] and t["progress"]<1 and t["status"]=="Waiting for 127.0.0.1…",(t["loading"],t["progress"],t["status"]))
        check(f"{lk}: picture while loading",shot(f"loading-{lk}"))
        t=wait(lambda: (lambda x: x if not x["loading"] else None)(state()["tabs"][0]),12) or state()["tabs"][0]
        check(f"{lk}: done: not loading, no line",not t["loading"] and t["status"]=="",(t["loading"],t["status"]))
    call("POST","/sb/framecheck",{"appearance":""})

def styles():
    front()
    B(act="closeall"); B(open=[f"http://127.0.0.1:{PORT}/p5.html"]); time.sleep(3)
    n0=len(logged())
    rules=lambda: pagejs("return [...document.styleSheets].filter(s=>s.href&&s.href.includes('flaky.css')).map(s=>{try{return s.cssRules.length}catch(e){return -1}})")
    check("the stylesheet loads with its rules",(rules() or [0])[0]>0,rules())
    # A stylesheet that fails after the page loaded (as when a dev server restarts and Vite swaps it).
    FLAKY["next"]="fail"
    pagejs("document.querySelector('link[rel=stylesheet]').href='/flaky.css?v=2'; return 1")
    got=wait(lambda: (lambda L: L if any("loaded again past the cache: fixed" in x for x in L) else None)(logged()[n0:]),15) or logged()[n0:]
    check("a stylesheet that fails after load: logged",any("flaky.css" in x and "its load failed" in x for x in got),got)
    check("…and repaired (loaded again past the cache)",any("loaded again past the cache: fixed" in x for x in got),got)
    check("…the page has its rules again",any(r>0 for r in (rules() or [])),rules())
    # A stylesheet that comes back empty (0 rules where it had rules).
    n1=len(logged()); FLAKY["next"]="empty"
    pagejs("const l=[...document.querySelectorAll('link[rel=stylesheet]')].pop(); l.href='/flaky.css?v=3'; return 1")
    got=wait(lambda: (lambda L: L if any("fixed" in x for x in L) else None)(logged()[n1:]),15) or logged()[n1:]
    check("a stylesheet that comes back empty: logged (0 rules, it had some)",any("0 rules (it had" in x for x in got),got)
    check("…and repaired",any("loaded again past the cache: fixed" in x for x in got),got)
    # A cancelled load (you click on before the page came) is not logged.
    n2=len(logged())
    pagejs(f"location.href='/slow.html'; setTimeout(()=>location.href='{P2}',400); return 1"); time.sleep(4)
    check("a cancelled load (-999) is not logged",not any("-999" in x for x in logged()[n2:]),logged()[n2:])
    # Copy page report.
    B(act="report"); r=wait(lambda: (lambda x: x if x.get("report") else None)(B()),5) or {}
    rep=r.get("report","")
    check("Copy page report: the page, its user agent, its stylesheets",("Page: " in rep) and ("User agent: " in rep) and ("Stylesheets:" in rep),rep[:200])

def recover():
    front()
    B(act="closeall"); time.sleep(0.5)
    n0=len(logged())
    # A server that does not run, then comes up: the panel says so, then the page comes by itself.
    UP=8767; URL=f"http://127.0.0.1:{UP}/p2.html"
    B(open=[URL])
    t=wait(lambda: (lambda x: x if x["tabs"] and x["tabs"][0]["trouble"] else None)(state()),10)
    tr=t and t["tabs"][0]["trouble"]
    check("a server that does not answer: the panel says so in words",bool(tr) and "does not answer" in tr["what"],tr)
    check("picture of the panel",shot("recover-panel"))
    time.sleep(4)
    srv=TS(("127.0.0.1",UP),H); threading.Thread(target=srv.serve_forever,daemon=True).start()
    t=wait(lambda: (lambda x: x if not x["tabs"][0]["trouble"] and x["tabs"][0]["title"].startswith("Order form") else None)(state()),15)
    check("the server came up: the page loads by itself",bool(t),state()["tabs"][0])
    check("browser.log: what, how long, how it ended",any("does not answer" in x and "the page came back" in x for x in logged()[n0:]),logged()[n0:])
    srv.shutdown()
    # An empty page (200, no body).
    B(open=[f"http://127.0.0.1:{PORT}/empty.html"])
    t=wait(lambda: (lambda x: x if x["tabs"][-1]["trouble"] else None)(state()),10)
    tr=t and t["tabs"][-1]["trouble"]
    check("an empty page: the panel says the server sent an empty page",bool(tr) and "empty page" in tr["what"],tr)
    B(act="closetab")
    # The page's process dies: it loads again by itself, once.
    B(act="closeall"); B(open=[P2]); time.sleep(2); n1=len(logged())
    how=B(act="crash").get("key_handled"); print("  crash:",how); time.sleep(0.5)
    t=wait(lambda: (lambda x: x if x["tabs"][0]["title"].startswith("Order form") and not x["tabs"][0]["trouble"] else None)(state()),15)
    check("a crashed page loads again by itself",bool(t),state()["tabs"][0])
    check("browser.log: the crash and that it loaded again",any("(crash)" in x and "loaded again" in x for x in logged()[n1:]),logged()[n1:])
    # A slot page: the slot, its folder and the command that starts its server (not run here).
    r=B(slotplan="https://us.simplero.12.test/admin/notices/523/edit")
    p=r.get("slotplan") or {}
    check("a slot page: slot 12, ~/Simplero-12, simplero-slot serve 12",p.get("slot")==12 and p.get("folder")=="~/Simplero-12" and p.get("command")=="simplero-slot serve 12",p)
    p=B(slotplan="https://help.simplerosites.30.test/courses").get("slotplan") or {}
    check("a sites page: slot 30",p.get("slot")==30,p)
    check("not a slot page: none",B(slotplan="https://us.simplero.internal:3093/admin").get("slotplan") is None)

def hide():
    front()
    # This session's tab is the one in front (a step before may have brought another session).
    call("POST","/check",{"id":sess()["sf"],"do":"bring","how":"fixed"}); time.sleep(1)
    B(act="closeall"); B(open=[P1,P2]); time.sleep(1.5)
    panel=lambda js: call("POST","/sb/eval",{"page":"banner","js":js}).get("result")
    r=B(key="b",give="page"); time.sleep(0.8); st=state()
    check("⌘B hides the browser",r["key_handled"] is True and st["hidden"] and st["page_window"]!="session",(st["hidden"],st["page_window"]))
    check("…its tabs stay",len(st["tabs"])==2,len(st["tabs"]))
    # The picture first: it moves the panel page into this session's window (a test copy is never
    # the active app, so the panel may still be in another session's window).
    check("picture: hidden, the panel's Browser button",shot("hidden"))
    lbl=wait(lambda: panel("const b=document.querySelector('[data-act=showbrowser]'); return b ? b.innerText : ''"),8) or ""
    check("the panel offers it again: Browser (2 tabs) ⌘B","Browser (2 tabs)" in lbl and "⌘B" in lbl,lbl)
    panel("const b=document.querySelector('[data-act=showbrowser]'); if (b) b.click(); return 1"); time.sleep(1)
    st=state()
    check("the panel's Browser button shows it again, as it was",not st["hidden"] and st["page_window"]=="session" and len(st["tabs"])==2,(st["hidden"],st["page_window"]))
    check("…and the panel's button goes",(panel("return !!document.querySelector('[data-act=showbrowser]')")) is False)
    r=B(key="b",give="page"); time.sleep(0.5)
    r=B(key="b",give="terminal"); time.sleep(0.5)
    check("⌘B again (from the terminal) shows it",r["key_handled"] is True and not state()["hidden"])
    # In this session (⌘I) over the browser: ⌘B shows the browser (the pane goes), it does not hide it.
    if state()["tool"]!="session": call("POST","/sb/tool",{"kind":"session"}); time.sleep(0.5)
    r=B(key="b",give="terminal"); time.sleep(0.5); st=state()
    check("⌘B with In this session over the browser: the pane goes, the browser shows",r["key_handled"] is True and st["tool"]=="" and not st["hidden"],(st["tool"],st["hidden"]))
    B(act="hide"); time.sleep(0.3)
    r=B(key="l",give="terminal"); time.sleep(0.8)
    check("⌘L shows it, with the keyboard in the address",not state()["hidden"] and state()["keyboard"]=="address",(state()["hidden"],state()["keyboard"]))
    B(act="hide"); time.sleep(0.3)
    # The link from this session's own terminal (its tty), as $BROWSER sends it.
    tty=next((t.get("tty","") for t in call("GET","/terminals")["terminals"] if t.get("id")==sess()["sf"]),"")
    call("POST","/sb/openlink",{"url":f"http://127.0.0.1:{PORT}/p3.html","tty":tty}); time.sleep(1)
    st=state()
    check("a new link shows it again",not st["hidden"] and any("p3.html" in x["url"] for x in st["tabs"]),st["hidden"])
    B(act="hide"); time.sleep(1.5)
    e=json.load(open(f"{DATA}/browser.json")).get(state()["key"],{})
    check("hidden is saved with the session (it stays hidden after a restart)",e.get("hidden") is True,e.get("hidden"))
    B(act="show")
    # No tabs: ⌘B opens the browser as ⌘L does (a new tab, the keyboard in the address field).
    B(act="closeall"); time.sleep(0.5)
    r=B(key="b",give="terminal"); time.sleep(0.8); st=state()
    check("⌘B with no tabs opens the browser: a new tab, the keyboard in the address",r["key_handled"] is True and st["open"] and len(st["tabs"])==1 and not st["hidden"] and st["keyboard"]=="address",(len(st["tabs"]),st["hidden"],st["keyboard"]))
    B(act="closeall")

KEYPOST=f"{D}/qk/keypost"
def press(spec):
    """A key as the keyboard sends it ("cmd+shift+b"), by this machine's layout (keypost --char), through
    the app's whole key path (/sb/keypress: the key monitors first, then the window)."""
    import subprocess
    out=subprocess.run([KEYPOST,"--char",spec],capture_output=True,text=True).stdout.split()
    call("POST","/sb/keypress",{"window":sess()["sf"],"keys":[[int(out[0]),int(out[1],16)]],"activate":True}); time.sleep(0.8)

def board():
    front()
    call("POST","/check",{"id":sess()["sf"],"do":"bring","how":"fixed"}); time.sleep(1)
    if state()["tool"]: call("POST","/sb/tool",{}); time.sleep(0.5)
    press("cmd+shift+b")
    check("⌘⇧B opens the Board",bool(wait(lambda: state()["tool"]=="board",6)),state()["tool"])
    time.sleep(0.5)   # the Board takes the keyboard (esc closes it)
    press("cmd+shift+b")
    check("⌘⇧B again closes the Board (while it has the keyboard)",bool(wait(lambda: state()["tool"]=="",6)),state()["tool"])
    # ⌘B while the Board is open: the Board closes and the browser shows.
    B(act="closeall"); B(open=[P1]); time.sleep(1); B(act="hide"); time.sleep(0.3)
    press("cmd+shift+b"); wait(lambda: state()["tool"]=="board",6); time.sleep(0.5)
    press("cmd+b")
    st=wait(lambda: (lambda x: x if x["tool"]=="" and not x["hidden"] else None)(state()),6) or state()
    check("⌘B while the Board is open: the Board closes, the browser shows",st["tool"]=="" and not st["hidden"] and len(st["tabs"])==1,(st["tool"],st["hidden"],len(st["tabs"])))
    press("cmd+b")
    st=state()
    check("⌘B again (real key) hides the browser",st["hidden"] and st["tool"]=="",(st["hidden"],st["tool"]))
    B(act="show"); B(act="closeall")

def browserkeys():
    """The keys of a real browser, while the browser has the keyboard."""
    front()
    B(act="closeall"); B(open=[P1]); time.sleep(2)
    K=lambda k,mods=None,give="page": B(key=k,give=give,**({"mods":mods} if mods else {}))
    url=lambda: state()["tabs"][[x["front"] for x in state()["tabs"]].index(True)]["page_url"]
    for k,mods,name in (("r",None,"⌘R reloads"),("r","cmd+shift","⌘⇧R reloads past the cache")):
        pagejs("window.__x=1; return 1")
        r=K(k,mods)
        ok=wait(lambda: pagejs("return window.__x===undefined"),8)
        check(name,r["key_handled"] is True and bool(ok),r["key_handled"])
    SLOW=f"http://127.0.0.1:{PORT}/slow.html"
    for k,mods,name in ((".",None,"⌘. stops a loading page"),("esc","none","esc in the page stops a loading page")):
        pagejs(f"location.href='{SLOW}?{k}{int(time.time()*1000)}'; return 1"); time.sleep(1.2)   # a new address: never from the cache
        before=state()["tabs"][0]["loading"]
        r=K(k,mods); time.sleep(0.8)
        check(name,before and r["key_handled"] is True and not state()["tabs"][0]["loading"],(before,r["key_handled"],r["keyboard"],[(x["loading"],x["page_url"][-28:]) for x in r["tabs"]]))
        B(act="closeall"); B(open=[P1]); time.sleep(2)
    pagejs(f"location.href='{P2}'; return 1"); wait(lambda: "p2.html" in url(),8)
    r=K("["); check("⌘[ in the page stays the sessions' back (not the page's)",r["key_handled"] is False and url().endswith("p2.html"),r["key_handled"])
    r=K("]"); check("⌘] in the page stays the sessions' forward",r["key_handled"] is False,r["key_handled"])
    K("left"); time.sleep(1.2); check("⌘← goes back",url().endswith("p1.html"),url())
    K("right"); time.sleep(1.2); check("⌘→ goes forward",url().endswith("p2.html"),url())
    K("left"); time.sleep(1.2)
    pagejs("document.querySelector('input').focus(); return 1"); time.sleep(0.3)
    K("left"); time.sleep(1.2); check("⌘← in a text field of the page moves the caret, the page stays",url().endswith("p1.html"),url())
    z=lambda: state()["tabs"][0]["zoom"]
    K("="); check("⌘+ zooms in",abs(z()-1.1)<0.01,z())
    K("="); check("⌘+ again",abs(z()-1.25)<0.01,z())
    K("-"); check("⌘− zooms out",abs(z()-1.1)<0.01,z())
    K("0"); check("⌘0 back to 100%",abs(z()-1)<0.01,z())
    K("="); time.sleep(1.5)
    e=json.load(open(f"{DATA}/browser.json")).get(state()["key"],{})
    check("the zoom is kept with the tab",abs((e.get("tabs",[{}])[0].get("z") or 0)-1.1)<0.01,e.get("tabs",[{}])[0].get("z"))
    K("0")
    B(open=[P2]); time.sleep(1.5)
    fr=lambda: [x["front"] for x in state()["tabs"]].index(True)
    check("two tabs, the second in front",fr()==1)
    K("tab","ctrl"); check("⌃⇥ next tab (round)",fr()==0,fr())
    K("tab","ctrl+shift"); check("⌃⇧⇥ previous tab",fr()==1,fr())
    K("right","cmd+shift"); time.sleep(0.8); check("⌘⇧→ next tab (round)",fr()==0,fr())
    # P1's text field still has the page's keyboard from the ⌘← check: out of it first.
    pagejs("document.activeElement && document.activeElement.blur(); return 1"); time.sleep(0.3)
    K("left","cmd+shift"); time.sleep(0.8); check("⌘⇧← previous tab",fr()==1,fr())
    r=K("}","cmd+shift"); check("⌘⇧] stays Ghostty's",r["key_handled"] is False,r["key_handled"])
    B(act="front",tab=0); time.sleep(1)
    pagejs("document.querySelector('input').focus(); return 1"); time.sleep(0.3)
    K("right","cmd+shift"); time.sleep(0.8); check("⌘⇧→ in a text field of the page selects text, the tab stays",fr()==0,fr())
    r=K("1"); check("⌘1 stays Switchboard's (the session's terminal tabs)",r["key_handled"] is False,r["key_handled"])
    r=K("[",give="terminal"); check("⌘[ with the terminal's keyboard stays Switchboard's (session back)",r["key_handled"] is False,r["key_handled"])

def spa():
    """⌘-arrows on a page that moves with history.pushState, with the app in front, many times
    (Calvin's app went away on ⌘← in such a page, 2026-11-29: a key loop between the page's
    view and the window). On this QA machine the copy comes to the front for it (open -a)."""
    import subprocess
    front()
    call("POST","/check",{"id":sess()["sf"],"do":"bring","how":"fixed"}); time.sleep(0.5)
    B(act="closeall"); B(open=[f"http://127.0.0.1:{PORT}/spa/0"]); time.sleep(2)
    pid0=json.load(open(f"{C}/api.json"))["pid"]
    def alive():
        try:
            call("GET","/sb/payload",t=10)
            return json.load(open(f"{C}/api.json"))["pid"]==pid0
        except Exception: return False
    for k in range(4): pagejs(f"history.pushState({{}},'','/spa/{k+1}'); return 1")
    path=lambda: (state()["tabs"][0]["page_url"] or "").split("8769")[-1]
    check("the page moved with pushState",path()=="/spa/4",path())
    subprocess.run(["open","-a",f"{D}/GSQA.app"]); time.sleep(2)
    B(key="x",give="page")   # the page has the keyboard
    sf=sess()["sf"]
    key=lambda k: call("POST","/sb/keycheck",{"pane":sf,"key":k,"send":True,"keep":True},t=20)
    try:
        key("down"); time.sleep(1)
        check("⌘↓ with the app in front: the app stays (it ended here before the fix)",alive())
        # The page scrolls with an animation: wait for it.
        y=wait(lambda: (lambda v: v if v and v>500 else None)(pagejs("return window.scrollY")),5)
        check("…and the page scrolled to its end",bool(y),y)
        key("up")
        y=wait(lambda: (lambda v: "top" if v is not None and v<50 else None)(pagejs("return window.scrollY")),5)
        check("⌘↑: back at the top",bool(y),pagejs("return window.scrollY"))
        key("left"); time.sleep(1.2)
        check("⌘← with the app in front: the app stays, the page went back",alive() and path()=="/spa/3",path())
        key("right"); time.sleep(1.2)
        check("⌘→: forward again",alive() and path()=="/spa/4",path())
        for k in ["left","right","down","up"]*5: key(k)
        time.sleep(2)
        check("20 more ⌘-arrows quickly: the app stays",alive())
        for k in ["left"]*3+["right"]*3: B(key=k,give="page")
        time.sleep(1)
        check("the toolbar's back and forward, 6 times quickly: the app stays",alive())
    except Exception as e:
        check("the app answered every key",False,type(e).__name__)

def notefix():
    """The note goes with the browser (hidden: gone; shown: back at its place), its ✕ and its
    drag work after hide/show, Bigger and Pop out, and it never goes over the sidebar."""
    front(); call("POST","/check",{"id":sess()["sf"],"do":"bring","how":"fixed"}); time.sleep(0.5)
    call("POST","/sb/framecheck",{"set":[0,0,1720,1080]}); time.sleep(1)
    B(act="closeall"); B(open=[P1]); time.sleep(1.5)
    B(note="A note for the hide check."); B(act="noteplace"); time.sleep(0.8)
    st=lambda: state()
    f0=st()["note"]["frame"]
    check("the note shows",len(f0)==4,f0)
    B(act="hide"); time.sleep(0.8); s1=st()
    check("browser hidden: its note is gone too",s1["hidden"] and s1["note_window"]=="none",(s1["hidden"],s1["note_window"]))
    B(act="show"); time.sleep(1); s2=st()
    check("browser shown: the note is back at its place",s2["note_window"]=="session" and s2["note"]["frame"]==f0,(s2["note"]["frame"],f0))
    def works(where):
        B(note_at=[20,20]); time.sleep(0.8); f=st()["note"]["frame"]; pf=st()["page_frame"]
        check(f"{where}: a drag moves the note",len(f)==4 and abs(f[0]-(pf[0]+20))<=2,(f,pf))
        B(act="noteclose"); time.sleep(0.6)
        check(f"{where}: ✕ closes the note",st()["note_window"]=="none",st()["note_window"])
        B(act="noteplace"); time.sleep(0.6)
    works("after hide and show")
    B(act="bigger"); time.sleep(1); B(act="smaller"); time.sleep(1)
    works("after Bigger and back")
    B(act="popout"); time.sleep(1.5); B(act="popin"); time.sleep(1)
    works("after Pop out and back")
    # It goes anywhere in the window: over the terminal, over the sidebar, and stays inside the
    # window. (Placed by note_at: the place a drag by its title bar sets, through the same code.
    # A test copy in the background takes no SwiftUI drag from made-up mouse events.)
    def put(wx,wy_top):
        """The note's top left at window point x, wy_top points below the window's top."""
        s=st(); pf=s["page_frame"]; top=pf[1]+pf[3]
        B(note_at=[wx-pf[0], top-(wh_content-wy_top)]); time.sleep(0.7)
        return st()
    wh=call("POST","/sb/framecheck",{}).get("front") or [0,0,1720,1080]
    B(act="noteplace"); time.sleep(0.6); s=st(); pf=s["page_frame"]
    sb=s["sidebar_frame"] or call("POST","/sb/framecheck",{}).get("sidebar_web") or []
    side=sb[0]+sb[2] if len(sb)==4 else 0
    check("the sidebar's place is known",side>0,sb)
    wh_content=sb[1]+sb[3] if len(sb)==4 else wh[3]-28
    # The pointer over each part of the note, over the page and over the terminal: the
    # pointing hand on ✕ and −, the open hand on the title bar, the I-beam on the text.
    def pointers(where):
        for at,want in (("close","pointingHand"),("fold","pointingHand"),("header","openHand"),("text","iBeam")):
            r=call("POST","/sb/notecursor",{"id":sess()["sf"],"at":at})
            check(f"note over {where}: the mouse on its {at}: the {want} pointer",r.get("pointer")==want and r.get("current")==want,(r.get("zone"),r.get("pointer"),r.get("current"),r.get("under")))
            if at in ("close","fold"):
                check(f"note over {where}: {at} under the mouse gets its hover background",r.get("hover")==at,r.get("hover"))
            if at=="close" and where=="the terminal": shot("note-close-hover")
        r=call("POST","/sb/notecursor",{"id":sess()["sf"],"at":"text"})
        check(f"note over {where}: off the buttons, no hover",r.get("hover")=="",r.get("hover"))
        return r
    B(note_at=[40,60]); time.sleep(0.7)
    r=pointers("the page")
    check("…and under it is the page",r.get("under")!="none" and "Surface" not in r.get("under",""),r.get("under"))
    s=put(side+60,200); f=s["note"]["frame"]
    r=pointers("the terminal")
    check("…and under it is the terminal",("Surface" in r.get("under","")) or ("Terminal" in r.get("under","")),r.get("under"))
    check("onto the terminal: it lies over the terminal",len(f)==4 and abs(f[0]-(side+60))<=2 and f[0]+f[2]<=pf[0],(f,side,pf[0]))
    check("…its place is kept",bool(s["note"]["pos"]),s["note"]["pos"])
    check("picture: the note over the terminal",shot("note-over-terminal"))
    B(act="hide"); time.sleep(0.8)
    check("over the terminal, browser hidden: the note is gone too",st()["note_window"]=="none")
    B(act="show"); time.sleep(1); s=st()
    check("browser shown: the note is back over the terminal",s["note"]["frame"]==f,(s["note"]["frame"],f))
    s=put(60,300); f=s["note"]["frame"]
    check("onto the sidebar: it lies over the sidebar",len(f)==4 and abs(f[0]-60)<=2 and f[0]+f[2]<=side,(f,side))
    check("picture: the note over the sidebar",shot("note-over-sidebar"))
    B(act="noteclose"); time.sleep(0.6)
    check("over the sidebar: ✕ closes the note",st()["note_window"]=="none",st()["note_window"])
    B(act="note"); time.sleep(0.8); f2=st()["note"]["frame"]
    check("⌘J shows it again at its place over the sidebar",f2==f,(f2,f))
    s=put(-3000,-3000); f=s["note"]["frame"]
    check("far up and left: it stops inside the window",len(f)==4 and 0<=f[0]<=6 and wh_content-6<=f[1]+f[3]<=wh_content,(f,wh_content))
    s=put(5000,5000); f=s["note"]["frame"]
    check("far down and right: it stops inside the window",len(f)==4 and f[0]+f[2]<=wh[2] and f[1]>=0,(f,wh))
    call("POST","/sb/framecheck",{"set":[0,0,1720,300]}); time.sleep(1.2); s=st(); f=s["note"]["frame"]; sb=s["sidebar_frame"] or call("POST","/sb/framecheck",{}).get("sidebar_web") or []
    ct=sb[1]+sb[3] if len(sb)==4 else 272
    check("a window shorter than the note: its title bar stays inside",len(f)==4 and f[1]+f[3]<=ct+1 and f[1]+f[3]-30>=0,(f,ct))
    call("POST","/sb/framecheck",{"set":[0,0,1720,1080]}); time.sleep(1)
    B(act="noteplace")

def touch():
    """Phone: the page works as if a finger uses it; out of Phone, as with a mouse."""
    front(); call("POST","/check",{"id":sess()["sf"],"do":"bring","how":"fixed"}); time.sleep(0.5)
    call("POST","/sb/framecheck",{"set":[0,0,1720,1080],"appearance":"light"}); time.sleep(1)
    T=f"http://127.0.0.1:{PORT}/touch.html"
    B(act="closeall"); B(open=[T]); time.sleep(2)
    # The touch script is Safari's Phone (Chrome's Phone is its own emulation: chromephone).
    if state()["tabs"][0].get("engine")=="chrome": B(act="engine"); time.sleep(3)
    js=lambda code: pagejs(code)
    mouse=lambda **kw: call("POST","/sb/pagemouse",dict(id=sess()["sf"],**kw))
    center=lambda sel: js(f"const r=document.querySelector('{sel}').getBoundingClientRect(); return [r.left+r.width/2, r.top+r.height/2]")
    def reset(): js("L.length=0; clicks=0; getSelection().removeAllRanges(); document.getElementById('list').scrollTop=0; return 1")
    for phone in (True,False):
        if phone: B(act="phone"); time.sleep(3)
        else: B(act="phone"); time.sleep(3)
        on=state()["tabs"][0].get("phone")
        where="Phone" if phone else "desktop"
        check(f"{where}: the tab is{'' if phone else ' not'} in Phone mode",bool(on)==phone,on)
        wait(lambda: js("return document.readyState==='complete' && !!document.getElementById('list')"),10); time.sleep(1)
        mm=js("return [matchMedia('(hover: none)').matches, matchMedia('(pointer: coarse)').matches, matchMedia('(hover: hover)').matches, matchMedia('(pointer: fine)').matches, 'ontouchstart' in window, navigator.maxTouchPoints]")
        want=[True,True,False,False,True,5] if phone else [False,False,True,True,False,0]
        check(f"{where}: matchMedia hover none / pointer coarse / hover hover / pointer fine, ontouchstart, maxTouchPoints",mm==want,mm)
        css=js("const c=getComputedStyle(document.body); return ['--hn','--pc','--hh','--pf','--late'].map(k=>c.getPropertyValue(k).trim())")
        want=["yes","yes","","","yes"] if phone else ["","","yes","yes",""]
        check(f"{where}: the stylesheets' media rules (also one added later) see {'a touch device' if phone else 'a mouse'}",css==want,css)
        cur=js("return getComputedStyle(document.getElementById('btn')).cursor + ' | ' + getComputedStyle(document.querySelector('.row span')).cursor")
        check(f"{where}: the pointer over the page is {'the round touch mark' if phone else 'the usual one'}",("image-set" in cur or "data:image/png" in cur)==phone,cur[:80])
        hov=js("let n=0; for (const sh of document.styleSheets){ try { const walk=rs=>{ for (const r of rs){ if (r.selectorText && r.selectorText.includes(':hover')) n++; if (r.cssRules) walk(r.cssRules);} }; walk(sh.cssRules);} catch(e){} } return n")
        if phone: check("Phone: no :hover rule is left in the page's stylesheets (they match the touched element)",hov==0,hov)
        else: check("desktop: the page's :hover rules are as written",hov>=3,hov)
        # (Hover from moving the mouse cannot be checked here: WebKit gives a window of an app in
        # the background no hover, also on the desktop. The stylesheet check above covers :hover.)
        # A tap on the button.
        reset(); b=center("#btn")
        mouse(path=[b]); time.sleep(0.4)
        seq=js("return L.filter(s=>!/^(mousemove|mouseover)/.test(s)).map(s=>s.split(':')[0]+(s.includes(':touch')?'(touch)':'')).join(' ')")
        n=js("return clicks")
        if phone:
            check("Phone: a tap gives touchstart → touchend → mousedown → mouseup → click (touch pointer events with them)",
                  seq=="pointerdown(touch) touchstart pointerup(touch) touchend mousedown mouseup click" and n==1,(seq,n))
            t=js("return L.find(s=>s.startsWith('touchstart'))")
            check("Phone: touchstart has 1 touch, 1 changed touch, and the press's clientX",t and t.startswith("touchstart:1/1@") and abs(int(t.split('@')[1])-round(b[0]))<=2,(t,b))
            check("Phone: touchend has no touches and 1 changed touch",bool(js("return L.some(s=>s.startsWith('touchend:0/1@'))")),js("return L.join(' ')"))
        else:
            check("desktop: a click gives mousedown → mouseup → click, no touch events",
                  "touchstart" not in seq and "mousedown" in seq and seq.endswith("click") and n==1,(seq,n))
        # A drag up in the list.
        reset(); r=center(".row:nth-child(5)")
        pts=[[r[0],r[1]-k*20] for k in range(0,13)]
        mouse(path=pts); time.sleep(1.2)
        top=js("return document.getElementById('list').scrollTop"); sel=js("return getSelection().toString()")
        n=js("return clicks"); tm=js("return L.some(s=>s.startsWith('touchmove'))")
        if phone:
            check("Phone: a drag of 240 scrolls the list, and a short fling takes it further",top>=255,(top,js("return window.__sbTouch.lastFling")))
            check("Phone: …and selects no text",sel=="",sel[:60])
            check("Phone: …and sends touchmove, no click",tm and not js("return L.includes('click')"),js("return L.join(' ')"))
            if top: check("picture: Phone with the touch mark on a list",shot_pointer("phone-touch",r))
        else:
            check("desktop: a drag selects text and does not scroll the list",top==0 and len(sel)>0,(top,sel[:40]))
        if phone:
            reset(); b=center("#btn")
            mouse(path=[b],hold_ms=800); time.sleep(0.3)
            check("Phone: a long press makes no click and no menu",js("return clicks")==0 and not js("return L.some(s=>s.startsWith('contextmenu'))"),js("return L.join(' ')"))
            reset(); hv=center("#hv"); mouse(path=[hv]); time.sleep(0.3)
            bg=js("return getComputedStyle(document.getElementById('hv')).backgroundColor")
            check("Phone: after a tap on it, its :hover rule applies (as on an iPhone)",bg=="rgb(255, 0, 0)",bg)
    B(act="closeall"); B(open=[P1]); time.sleep(1)

def shot_pointer(name,xy):
    r=call("GET",f"/sb/browsershot?id={sess()['sf']}&pointer={xy[0]},{xy[1]}")
    if "png" not in r: print(r); return False
    p=f"/tmp/cefbqa-{name}.png"; open(p,"wb").write(base64.b64decode(r["png"])); print("  picture:",p); return True

def notesend():
    """⌘↩ in your part of the note sends it to the session, with the page and the note."""
    import subprocess
    first=(subprocess.run(["id","-F"],capture_output=True,text=True).stdout.strip().split() or ["Me"])[0]
    front(); call("POST","/check",{"id":sess()["sf"],"do":"bring","how":"fixed"}); time.sleep(0.5)
    call("POST","/sb/framecheck",{"set":[0,0,1720,1080],"appearance":"light"}); time.sleep(1)
    B(act="closeall"); B(open=[P1]); time.sleep(2)
    B(note="Save row: one line\nEmpty title: an error"); B(act="noteplace"); time.sleep(0.6)
    st=state()
    url=st["tabs"][0]["page_url"]
    sf=sess()["sf"]
    said=lambda: text(sf,80).count("You said: About ")
    n0=said()
    B(you="LGTM")
    r=B(key="return",give="note"); time.sleep(0.5)
    check("⌘↩ is taken while your part has the keyboard",r.get("you_focused") is True and r.get("key_handled") is True,(r.get("you_focused"),r.get("key_handled")))
    want=f'About {url} — your note: "Save row: one line; Empty title: an error" — {first}: LGTM'
    got=wait(lambda: said()>n0,10)
    t=text(sf,80)
    check("the session gets one message with the page, the note's bullets and your text",said()==n0+1 and ("You said: "+want) in t.replace("\n",""),(said()-n0,want,t[-400:]))
    st=state(); nt=st["note"]
    check("your part is empty again",nt["you"]=="",nt["you"])
    check("…and the Sent line has your text and the session",nt["sent"]=="LGTM" and nt["sent_to"]!="",(nt["sent"],nt["sent_to"]))
    check("switchboard-note keeps what you sent under You (sent):","\nYou (sent):\nLGTM" in nt["text"],nt["text"])
    check("picture: the note with its Sent line",shot("note-sent"))
    r=B(key="return",give="note"); time.sleep(1)
    check("⌘↩ with nothing written sends nothing",said()==n0+1,said()-n0)
    # A session that does not run: the text stays, and the note says so.
    N3="browser-qa-stop"
    if not byname(N3):
        call("POST","/sb/op",{"op":"new","login":"~/.claude","cwd":"~/switchboard-qa","prompt":"hello","name":N3,"focus":False,"select":False})
    e=wait(lambda: byname(N3),30)
    if not e: check("the third session runs",False); return
    call("POST","/sb/browser",{"id":e["sf"],"open":[P2]}); time.sleep(1.5)
    k=e["k"]
    # Its agent stops (its process, by its checked id); the tab and its browser stay.
    out=subprocess.run(["pgrep","-f","--",f"--name {N3}"],capture_output=True,text=True).stdout.split()
    for pid in out:
        cmd=subprocess.run(["ps","-p",pid,"-o","command="],capture_output=True,text=True).stdout
        if "fakebin/claude" in cmd and f"--name {N3}" in cmd: os.kill(int(pid),15)
    check("the third session stops running",bool(wait(lambda: not (ent(k) or {}).get("o"),40)),ent(k) and ent(k).get("o"))
    r=call("POST","/sb/sendyou",{"k":k,"you":"Looks right"})
    check("a session that does not run: nothing is sent, and the note says to start it",
          not r["sent_now"] and r["problem"]=="The session does not run. Start it, then press ⌘↩ again.",r)
    check("…and your text stays",r["you"]=="Looks right",r["you"])
    B(act="closeall"); B(open=[P1]); time.sleep(1)

def manytabs():
    """Many tabs: the tab row stays inside the browser, and the toolbar and page fill it from the
    handle to the right edge (at its normal width and in Bigger)."""
    front(); call("POST","/check",{"id":sess()["sf"],"do":"bring","how":"fixed"}); time.sleep(0.5)
    call("POST","/sb/framecheck",{"set":[0,0,1840,1100]}); time.sleep(1)
    B(act="closeall"); B(open=[f"http://127.0.0.1:{PORT}/p1.html?t={i}" for i in range(24)]); time.sleep(3)
    if state()["big"]: B(act="smaller"); time.sleep(1)
    s0=state()
    check("24 tabs: they are Chrome tabs",all(t.get("engine")=="chrome" for t in s0["tabs"]),{t.get("engine") for t in s0["tabs"]})
    for where in ("normal","bigger"):
        if where=="bigger":
            B(act="bigger"); time.sleep(1.5)
            h=handle("bigger"); w=state()["page_frame"][2]+12
            edge(name="bigger",drag=w-1440); time.sleep(0.6)
        time.sleep(0.5)
        s=state(); pf=s["page_frame"]; tr=s.get("tabrow_frame") or []; h=handle(where)
        # The Chrome page's own views fill its place, and the page is laid out at that size.
        hf,cf=s.get("holder_frame") or [],s.get("chrome_frames") or []
        check(f"{where}, 24 tabs: Chrome's views fill the page's place",bool(hf) and len(cf)>=3 and all(all(abs(a-b)<=1 for a,b in zip(f,hf)) for f in cf[:4]),(hf,cf[:4]))
        iw=pagejs("return [innerWidth, innerHeight]")
        check(f"{where}, 24 tabs: the page's innerWidth × innerHeight is its place's size",iw and hf and abs(iw[0]-hf[2])<=2 and abs(iw[1]-hf[3])<=2,(iw,hf[2:] if hf else None))
        check(f"{where}, 24 tabs: all 24 tabs are there",len(s["tabs"])==24,len(s["tabs"]))
        check(f"{where}, 24 tabs: the page starts at the handle",h and abs(h["x"]+12-pf[0])<=1,(h and h["x"],pf))
        check(f"{where}, 24 tabs: the page reaches the window's right edge",abs(pf[0]+pf[2]-1840)<=1,pf)
        check(f"{where}, 24 tabs: the tab row is as wide as the page and starts where it starts",len(tr)==2 and abs(tr[0]-pf[0])<=1 and abs(tr[1]-pf[2])<=1,(tr,pf))
        check(f"picture: {where} with 24 tabs",shot(f"manytabs-{where}"))
    B(act="smaller"); time.sleep(1)
    B(act="closeall"); B(open=[P1]); time.sleep(1)

def plusmenu():
    """The tab row's + menu: New tab and New tab in Safari; the Safari item opens a Safari tab."""
    front()
    B(act="closeall"); B(open=[P1]); time.sleep(2)
    n=len(state()["tabs"])
    r=call("POST","/sb/cef",{"id":sess()["sf"],"act":"plusmenu"}); print("  plusmenu:",{k:r.get(k) for k in ("plus_at","hit","error")})
    check("the + menu lists New tab and New tab in Safari",r.get("items")==["New tab","New tab in Safari"],r.get("items") or r.get("error"))
    r=call("POST","/sb/cef",{"id":sess()["sf"],"act":"plusmenu","pick":"New tab in Safari"}); time.sleep(1)
    st=state(); new=[t for t in st["tabs"] if not t["url"]]
    check("New tab in Safari (the + menu) opens a Safari tab",len(st["tabs"])==n+1 and new and new[0]["engine"]=="safari",[(t["engine"],t["url"]) for t in st["tabs"]])

def edge(**kw): return call("POST","/sb/edgecheck",kw)
def handle(name):
    """That handle in the front window, or None."""
    try: return edge(name=name)["before"]
    except Exception: return None

def bigwidth():
    """The browser's left edge is a handle you drag (normal width and Bigger); Bigger has no rail
    and goes up to the whole window; both widths are saved."""
    front(); call("POST","/check",{"id":sess()["sf"],"do":"bring","how":"fixed"}); time.sleep(0.5)
    B(act="closeall"); B(open=[P1]); time.sleep(1.5)
    w,h=1512,982
    call("POST","/sb/framecheck",{"set":[0,0,w,h]}); time.sleep(1.5)
    # Normal width.
    hn=handle("normal"); pf=state()["page_frame"]
    check("normal: the handle is 12 points wide, the whole height",hn and hn["width"]==12 and hn["height"]>=h-60,hn)
    check("normal: the handle is the browser's left edge",hn and abs(hn["x"]+hn["width"]-pf[0])<=1,(hn,pf))
    for at in (0,1):
        r=edge(name="normal",at=at)
        check(f"normal: the mouse at the handle's {'left' if at==0 else 'right'} edge is on the handle",r["hit_is_handle"],r["hit"])
    r=edge(name="normal",hover=True)
    check("normal: at rest, a 1-point line",r["before"]["line"]==1,r["before"])
    check("normal: under the mouse, the line is 3 points (wider, and the accent color)",r["hovered"]["hovering"] and r["hovered"]["line"]==3,r["hovered"])
    check("normal: under the mouse, the resize pointer",r["hovered"]["pointer_is_resize"],r["hovered"])
    check("picture: normal width, the handle under the mouse",shot("handle-normal-hover"))
    w0=pf[2]
    r=edge(name="normal",drag=-150); pf=state()["page_frame"]
    check("normal: the line stays wide while you drag",r["while_dragging"]["dragging"] and r["while_dragging"]["line"]==3,r["while_dragging"])
    sb=state()["sidebar_frame"]; most=w-(sb[0]+sb[2]+7)-12-420
    check(f"normal: dragged 150 to the left, the page is 150 wider (at most {most}: the terminal keeps 420)",abs(pf[2]-min(w0+150,most))<=2,(w0,pf[2],most))
    check("normal: the width is saved",abs(r["pane_width_saved"]-pf[2])<=1,(r["pane_width_saved"],pf[2]))
    r=edge(name="normal",drag=3000); pf=state()["page_frame"]
    check("normal: dragged far right, it stops at 320 (the page stays)",abs(pf[2]-320)<=2,pf[2])
    r=edge(name="normal",drag=-3000); pf=state()["page_frame"]; side=state()["sidebar_frame"]
    term=pf[0]-12-(side[0]+side[2]+7)
    check("normal: dragged far left, the terminal keeps 420",abs(term-420)<=3,term)
    r=edge(name="normal",drag=(pf[2]-600)); normal=state()["page_frame"]
    check("normal: back to 600",abs(normal[2]-600)<=2,normal[2])
    # Bigger: no rail, its own handle.
    B(act="bigger"); time.sleep(1.5); s=state(); pf=s["page_frame"]; hb=handle("bigger")
    check("Bigger: a handle at its left edge, 12 points wide",hb and hb["width"]==12,hb)
    check("Bigger: no rail (the page starts right at the handle)",hb and abs(hb["x"]+12-pf[0])<=1,(hb,pf))
    check("Bigger: at the window's right edge",abs(pf[0]+pf[2]-w)<=2,pf)
    r=edge(name="bigger",hover=True)
    check("Bigger: under the mouse, a 3-point line and the resize pointer",r["hovered"]["line"]==3 and r["hovered"]["pointer_is_resize"],r["hovered"])
    r=edge(name="bigger",drag=-5000); s=state(); pf=s["page_frame"]; hb=handle("bigger")
    check("Bigger: dragged far left, it takes the whole window",hb and hb["x"]<=0.5 and abs(pf[0]+pf[2]-w)<=2 and abs(pf[2]-(w-12))<=2,(hb,pf))
    check("Bigger: the whole window width is saved",abs(r["big_width_saved"]-w)<=1,r["big_width_saved"])
    nf=s["note"]["frame"]
    check("picture: Bigger at the whole window width",shot("bigger-full"))
    r=edge(name="bigger",drag=600); pf=state()["page_frame"]
    check("Bigger: dragged 600 back, 600 narrower",abs(pf[2]-(w-12-600))<=2,pf[2])
    check("Bigger: that width is saved",abs(r["big_width_saved"]-(w-600))<=1,r["big_width_saved"])
    r=edge(name="bigger",drag=5000); pf=state()["page_frame"]
    check("Bigger: dragged far right, it stops at the normal width (it always covers it)",abs(pf[2]-normal[2])<=2,(pf[2],normal[2]))
    r=edge(name="bigger",drag=-(1000-pf[2]-12)); pf=state()["page_frame"]
    check("Bigger: 1000 wide",abs(pf[2]+12-1000)<=2,pf[2])
    B(act="smaller"); time.sleep(1.2); s=state()
    check("Smaller: the normal width, as it was",not s["big"] and abs(s["page_frame"][2]-normal[2])<=1,(s["page_frame"],normal))
    check("Smaller: the Bigger handle is gone",handle("bigger") is None)
    B(act="bigger"); time.sleep(1.2)
    check("Bigger again: its own width (1000) came back",abs(state()["page_frame"][2]+12-1000)<=2,state()["page_frame"])
    B(act="smaller"); time.sleep(1)
    for name,(ww,hh) in (("laptop",(1512,982)),("big screen",(3440,1440))):
        call("POST","/sb/framecheck",{"set":[0,0,ww,hh]}); time.sleep(1.5)
        B(act="bigger"); time.sleep(1.5)
        check(f"{name}: picture of Bigger",shot(f"bigger-{name.replace(' ','-')}"))
        B(act="smaller"); time.sleep(1)
    json.dump({"pane":600,"big":1000},open("/tmp/cefbqa-widths.json","w"))
    call("POST","/sb/framecheck",{"set":[0,0,1720,1080]})

def widthsafter():
    """After a restart: the normal width and Bigger's width are the ones dragged before."""
    want=json.load(open("/tmp/cefbqa-widths.json"))
    front(); call("POST","/check",{"id":sess()["sf"],"do":"bring","how":"fixed"}); time.sleep(0.5)
    call("POST","/sb/framecheck",{"set":[0,0,1512,982]}); time.sleep(1.5)
    if not state()["open"]: B(open=[P1]); time.sleep(1.5)
    if state()["hidden"]: B(act="show"); time.sleep(1)
    if state()["big"]: B(act="smaller"); time.sleep(1)
    check("after a restart: the normal width came back",abs(state()["page_frame"][2]-want["pane"])<=2,state()["page_frame"])
    B(act="bigger"); time.sleep(1.5)
    check("after a restart: Bigger's width came back",abs(state()["page_frame"][2]+12-want["big"])<=2,state()["page_frame"])
    B(act="smaller"); time.sleep(1)
    call("POST","/sb/framecheck",{"set":[0,0,1720,1080]})

def formqa():
    """The New session form takes the room it needs, over the window."""
    front(); call("POST","/check",{"id":sess()["sf"],"do":"bring","how":"fixed"}); time.sleep(0.5)
    side=lambda js: call("POST","/sb/eval",{"js":js}).get("result")
    fc=lambda b=None: call("POST","/sb/framecheck",b or {})
    for name,(w,h) in (("laptop",(1512,982)),("big screen",(3440,1440))):
        fc({"set":[0,0,w,h]}); time.sleep(1.5)
        narrow=(fc().get("sidebar_web") or [0,0,0,0])[2]
        side("Sessions.openNewForm(); return 1")
        r=wait(lambda: (lambda x: x if x.get("form_open") else None)(fc()),8) or fc()
        sw=(r.get("sidebar_web") or [0,0,0,0])[2]
        want=min(720,w-32)
        check(f"{name}: the form opens over the window, {want} wide (the sidebar is {narrow})",r.get("form_open") and abs(sw-want)<=2,(sw,narrow))
        rows=side("return [...document.querySelectorAll('#newform .logins')].filter(r=>r.offsetParent).map(r=>new Set([...r.children].filter(c=>c.offsetParent).map(c=>c.offsetTop)).size)")
        check(f"{name}: every chip row is on one line",bool(rows) and all(n==1 for n in rows),rows)
        th=side("return document.querySelector('#newform textarea').offsetHeight")
        check(f"{name}: the message box is taller (about 6 lines)",(th or 0)>=120,th)
        check(f"{name}: picture of the form",shot(f"newform-{name.replace(' ','-')}"))
        if name=="laptop":
            side("const t=document.querySelector('#newform textarea'); t.value='a draft from formqa'; t.dispatchEvent(new Event('input',{bubbles:true})); return 1")
            side("document.querySelector('#newform textarea').dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true})); return 1")
            r=wait(lambda: (lambda x: x if not x.get("form_open") else None)(fc()),6) or fc()
            check("Esc closes it, and the page is its column's width again",not r.get("form_open") and abs((r.get("sidebar_web") or [0,0,0,0])[2]-narrow)<=2,r.get("sidebar_web"))
            side("Sessions.openNewForm(); return 1"); time.sleep(1)
            check("…the draft stays",side("return document.querySelector('#newform textarea').value")=="a draft from formqa")
            hit=side("const e=document.elementFromPoint(innerWidth-60, innerHeight-60); return e ? e.id : ''")
            check("outside the form, right of the sidebar, is the scrim (a click there closes it)",hit=="scrim",hit)
            side("document.elementFromPoint(innerWidth-60, innerHeight-60).click(); return 1")
            r=wait(lambda: (lambda x: x if not x.get("form_open") else None)(fc()),6) or fc()
            check("a click outside closes it",not r.get("form_open"))
            side("Sessions.openNewForm(); return 1"); time.sleep(1)
            check("…the draft stays",side("return document.querySelector('#newform textarea').value")=="a draft from formqa")
            before=set(x["k"] for x in payload()["s"])
            side("const t=document.querySelector('#newform textarea'); t.value='hello'; t.dispatchEvent(new Event('input',{bubbles:true})); const n=document.querySelector('#newform input'); if(n){n.value='formqa-start'; n.dispatchEvent(new Event('input',{bubbles:true}));} document.querySelector('#newform .go').click(); return 1")
            new=wait(lambda: next((x for x in payload()["s"] if x["k"] not in before and x.get("o")),None),30)
            check("typing and Start make a new session",bool(new),new and new.get("n"))
        else:
            side("document.querySelector('#newform textarea').dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true})); return 1"); time.sleep(1)
    fc({"set":[0,0,1720,1080]})

def saved():
    front()
    if not state()["open"]: B(open=[P1,P2,DOC])
    B(you="kept after a restart"); time.sleep(1.5)
    st=state()
    p=f"{DATA}/browser.json"
    j=json.load(open(p)) if os.path.exists(p) else {}
    e=j.get(st["key"],{})
    check("browser.json has the session's tabs",[x["u"] for x in e.get("tabs",[])]==[x["url"] for x in st["tabs"]],e.get("tabs"))
    # The note belongs to its tab: the tab in front has it.
    f=e.get("tabs",[])[e.get("f",0)] if e.get("tabs") else {}
    check("browser.json has the note (with its tab)",f.get("n",{}).get("you")=="kept after a restart",f.get("n"))
    print("  after a restart (launch.sh, then `browserqa.py saved` again) the same tabs must show.")

def engine():
    """Chrome is the default; the toolbar's Chrome / Safari button loads the same page in the other
    engine; the tab keeps its engine (browser.json); the menu's New tab in Safari."""
    front()
    B(act="closeall"); B(open=[P1]); time.sleep(2)
    st=state(); t=st["tabs"][0]
    check("a new tab is Chrome",t["engine"]=="chrome" and t["engine_live"]=="chrome",(t["engine"],t["engine_live"]))
    ua=pagejs("return navigator.userAgent")
    check("…and its page says Chrome",ua and "Chrome/" in ua and "Version/" not in ua,ua and ua[:90])
    B(act="engine"); time.sleep(3)
    st=state(); t=st["tabs"][0]
    ua=pagejs("return navigator.userAgent")
    check("the engine button: Safari, the same page",t["engine"]=="safari" and "p1.html" in t["url"] and t["title"].startswith("Edit price"),(t["engine"],t["url"],t["title"]))
    check("…and its page says Safari (WebKit)",ua and "Chrome/" not in ua and "AppleWebKit" in ua,ua and ua[:90])
    time.sleep(1.5)
    e=json.load(open(f"{DATA}/browser.json")).get(st["key"],{})
    check("browser.json keeps the tab's engine",[x.get("e") for x in e.get("tabs",[])][:1]==["safari"],[x.get("e") for x in e.get("tabs",[])])
    B(act="engine"); time.sleep(3)
    t=state()["tabs"][0]
    check("the engine button again: Chrome, the same page",t["engine"]=="chrome" and "p1.html" in t["url"] and pagejs("return document.title").startswith("Edit price"),(t["engine"],t["url"]))
    B(act="newtab_safari"); time.sleep(1)
    st=state(); t=st["tabs"][-1] if not st["tabs"][-1]["doc"] else st["tabs"][-2]
    check("New tab in Safari: a Safari tab",t["engine"]=="safari",[(x["engine"],x["url"]) for x in st["tabs"]])
    B(act="closetab")
    # Find, in both engines.
    for eng in ("chrome","safari"):
        if state()["tabs"][0]["engine"]!=eng: B(act="engine",tab=0); time.sleep(3)
        B(act="front",tab=0); time.sleep(0.5)
        B(act="find",text="price"); time.sleep(1.5)
        t=state()["tabs"][0]
        check(f"{eng}: ⌘F finds on the page and counts",t["finding"] and "found" in t["find_result"],t["find_result"])
        B(act="find",text="zzqqxx"); time.sleep(1.5)
        check(f"{eng}: a text not on the page: Not found",state()["tabs"][0]["find_result"]=="Not found",state()["tabs"][0]["find_result"])
        call("POST","/sb/docpane",{}) if False else None
    if state()["tabs"][0]["engine"]!="chrome": B(act="engine",tab=0); time.sleep(3)
    # Zoom in both engines (⌘+ through the browser's keys).
    for eng in ("chrome","safari"):
        if state()["tabs"][0]["engine"]!=eng: B(act="engine",tab=0); time.sleep(3)
        w0=pagejs("return innerWidth")
        B(key="=",give="page"); time.sleep(1)
        w1=pagejs("return innerWidth")
        check(f"{eng}: ⌘+ zooms the page (fewer CSS pixels across)",state()["tabs"][0]["zoom"]>1 and w1 and w0 and w1<w0,(w0,w1,state()["tabs"][0]["zoom"]))
        B(key="0",give="page"); time.sleep(0.8)
    if state()["tabs"][0]["engine"]!="chrome": B(act="engine",tab=0); time.sleep(3)
    shot("engine-chrome")

def chromephone():
    """Phone in Chrome: Chrome's own device emulation (393 wide at 3×, the iPhone user agent,
    touch: a click is a tap, a drag scrolls, hover none, pointer coarse); no context menu."""
    front(); call("POST","/sb/framecheck",{"set":[0,0,1720,1080]}); time.sleep(1)
    T=f"http://127.0.0.1:{PORT}/touch.html"
    B(act="closeall"); B(open=[T]); time.sleep(2)
    B(act="phone"); time.sleep(3)
    wait(lambda: pagejs("return document.readyState==='complete' && !!document.getElementById('list')"),10); time.sleep(1)
    v=pagejs("return [innerWidth, devicePixelRatio, /iPhone/.test(navigator.userAgent), matchMedia('(hover: none)').matches, matchMedia('(pointer: coarse)').matches, 'ontouchstart' in window, navigator.maxTouchPoints]")
    check("Chrome Phone: 393 wide at 3×, iPhone user agent, hover none, pointer coarse, touch, 5 touch points",v==[393,3,True,True,True,True,5],v)
    mouse=lambda **kw: call("POST","/sb/pagemouse",dict(id=sess()["sf"],**kw))
    center=lambda sel: pagejs(f"const r=document.querySelector('{sel}').getBoundingClientRect(); return [r.left+r.width/2, r.top+r.height/2]")
    pagejs("L.length=0; clicks=0; return 1"); b=center("#btn")
    mouse(path=[b]); time.sleep(0.6)
    seq=pagejs("return L.filter(s=>!/^(mousemove|mouseover)/.test(s)).map(s=>s.split(':')[0]+(s.includes(':touch')?'(touch)':'')).join(' ')")
    check("Chrome Phone: a click is a tap (touch events, then the click)","touchstart" in seq and "touchend" in seq and seq.endswith(("click","click(touch)")) and pagejs("return clicks")==1,seq)
    pagejs("L.length=0; document.getElementById('list').scrollTop=0; getSelection().removeAllRanges(); return 1")
    r=center(".row:nth-child(5)"); mouse(path=[[r[0],r[1]-k*20] for k in range(0,13)]); time.sleep(1.5)
    top=pagejs("return document.getElementById('list').scrollTop"); sel=pagejs("return getSelection().toString()")
    check("Chrome Phone: a drag scrolls the list and selects nothing",top and top>=150 and sel=="",(top,sel[:40]))
    pagejs("L.length=0; clicks=0; return 1"); b=center("#btn")
    mouse(path=[b],hold_ms=900); time.sleep(0.8)
    menu=call("POST","/sb/cef",{"id":sess()["sf"],"act":"state"}).get("menu_open")
    check("Chrome Phone: a long press opens no menu",not menu,(menu,pagejs("return L.join(' ')")))
    shot("chrome-phone")
    B(act="phone"); time.sleep(3)
    v=pagejs("return [innerWidth>393, /iPhone/.test(navigator.userAgent), matchMedia('(hover: hover)').matches]")
    check("Chrome Phone off: full width, the Mac user agent, a mouse again",v==[True,False,True],v)

steps=sys.argv[1:] or ["all"]
def _has(*names): return any(x in names for x in steps)
if _has("start","all"): start()
if _has("tabs","all"): tabs()
if _has("note","all"): note()
if _has("keys","all"): keys()
if _has("links","all"): links()
if _has("shots","all"): shots()
if _has("review","all"): review()
if _has("system","all"): system()
if _has("phone","all"): phone()
if _has("outside","all"): outside()
if _has("loading","all"): loading()
if _has("styles","all"): styles()
if _has("recover","all"): recover()
if _has("hide","all"): hide()
if _has("board","all"): board()
if _has("browserkeys","all"): browserkeys()
if _has("spa","all"): spa()
if _has("notefix","all"): notefix()
if _has("bigwidth","all"): bigwidth()
if _has("formqa","all"): formqa()
if _has("touch","all"): touch()
if _has("notesend","all"): notesend()
if _has("manytabs","all"): manytabs()
if _has("plusmenu","all"): plusmenu()
if _has("engine","all"): engine()
if _has("chromephone","all"): chromephone()
if _has("saved","all"): saved()
if _has("widthsafter"): widthsafter()
print("FAILS:",fails if fails else "none")
