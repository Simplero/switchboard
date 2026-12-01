# The Chrome page fills its place in the browser (no window picture first: a picture lays the window
# out and would hide a page that did not follow its place). On the M4 (launch-cef.sh first).
#   sizeqa.py open      a session "size-qa" with a page (then quit and launch again: the tab comes back)
#   sizeqa.py check     the page's views and its innerWidth / innerHeight against its place, after
#                       the launch, a window resize, a drag of the handle, Bigger, a session switch
import sys, time, json
import cefqa as q
fails = []
def check(name, ok, extra=""):
    print(("PASS " if ok else "FAIL ") + name + (" · " + str(extra) if extra != "" else ""), flush=True)
    if not ok: fails.append(name)
NAME = "size-qa"
def sid():
    s = q.byname(NAME)
    if not s:
        # After a launch: the session's row is there, not running; opening it brings its tabs back.
        row = next((x for x in q.payload()["s"] if x.get("n") == NAME), None)
        if row:
            print("  reopening", row["k"], q.call("POST", "/sb/op", {"op": "open", "k": row["k"], "focus": True}).get("message"))
            s = q.wait(lambda: q.byname(NAME), 30)
    if not s:
        q.call("POST", "/sb/op", {"op": "new", "login": "~/.claude", "cwd": "~/switchboard-qa", "prompt": "hello", "name": NAME, "focus": True, "select": True})
        s = q.wait(lambda: q.byname(NAME), 30)
    return s["sf"]
def st(sf): return q.call("GET", f"/sb/browser?id={sf}")
def inner(sf):
    r = q.call("POST", "/sb/eval", {"pane": sf, "js": "return [innerWidth, innerHeight, devicePixelRatio]"})
    return r.get("result")
def fits(label, sf, settle=1.5):
    time.sleep(settle)
    s = st(sf)
    hf, cf = s.get("holder_frame") or [], s.get("chrome_frames") or []
    ok = bool(hf) and len(cf) >= 3 and all(all(abs(a - b) <= 1 for a, b in zip(f, hf)) for f in cf[:4])
    check(f"{label}: Chrome's views fill the page's place", ok, {"holder": hf, "views": cf[:4]})
    iw = inner(sf); z = (s["tabs"][[t["front"] for t in s["tabs"]].index(True)]["zoom"] if s["tabs"] else 1) or 1
    ok2 = bool(iw) and bool(hf) and abs(iw[0] * z - hf[2]) <= 2 and abs(iw[1] * z - hf[3]) <= 2
    check(f"{label}: the page's innerWidth × innerHeight is the place's size", ok2, {"inner": iw, "place": hf[2:] if hf else None})
cmd = sys.argv[1]
if cmd in ("open", "both"):
    sf = sid(); q.call("POST", "/focus", {"id": sf})
    q.call("POST", "/sb/framecheck", {"set": [0, 0, 1650, 1080]}); time.sleep(1)
    q.call("POST", "/sb/browser", {"id": sf, "act": "closeall"})
    q.call("POST", "/sb/browser", {"id": sf, "open": [q.ADMIN]}); time.sleep(4)
    fits("first open", sf)
    print("opened", sf)
if cmd in ("check", "both"):
    sf = sid(); q.call("POST", "/focus", {"id": sf}); time.sleep(2)
    print("  tabs:", [(t["engine"], t["url"], t["loaded"]) for t in st(sf)["tabs"]])
    if cmd == "check": fits("after a launch (the tab came back from browser.json)", sf, settle=4)
    q.call("POST", "/sb/framecheck", {"set": [0, 0, 1500, 1000]}); fits("after a window resize", sf)
    q.call("POST", "/sb/framecheck", {"set": [0, 0, 1700, 1080]}); fits("after another window resize", sf)
    q.call("POST", "/sb/edgecheck", {"name": "normal", "drag": -120}); fits("after a drag of the handle", sf)
    q.call("POST", "/sb/browser", {"id": sf, "act": "bigger"}); fits("Bigger", sf)
    q.call("POST", "/sb/browser", {"id": sf, "act": "smaller"}); fits("Smaller", sf)
    q.call("POST", "/sb/browser", {"id": sf, "act": "popout"}); time.sleep(1)
    q.call("POST", "/sb/browser", {"id": sf, "act": "popin"}); fits("after Pop out and back", sf)
    q.call("POST", "/sb/browser", {"id": sf, "act": "hide"}); time.sleep(0.5)
    q.call("POST", "/sb/browser", {"id": sf, "act": "show"}); fits("after Hide and show", sf)
    q.call("POST", "/sb/browser", {"id": sf, "open": [q.MODERN]}); time.sleep(2)
    q.call("POST", "/sb/browser", {"id": sf, "act": "front", "tab": 0}); fits("after a tab switch", sf)
    other = q.byname("cef-qa") or None
    o = q.sid() if True else None
    q.call("POST", "/focus", {"id": o}); time.sleep(1.5)
    q.call("POST", "/focus", {"id": sf}); fits("after a session switch and back", sf)
    print("FAILS:", fails if fails else "none")
if cmd == "race":
    sf = sid()
    for i in range(3):
        r = q.call("POST", "/sb/cef", {"id": sf, "act": "racecheck", "url": q.ADMIN}, t=60)
        ok = r.get("cef_view") == r.get("host") and r.get("inner") == [700, 900]
        check(f"a page whose place grew before CEF's view came fills it (try {i + 1})", ok, r)
    print("FAILS:", fails if fails else "none")
