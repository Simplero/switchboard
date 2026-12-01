# 1Password in Chrome tabs, on the M4 (launch-cef.sh first). Does not sign in.
import os, json, time, base64, subprocess
import cefqa as q
D = os.path.expanduser("~/switchboard-qa"); C = f"{D}/cefqa"
ID = "aeblfdkhhhdcdjpifhhbdiojplfjncoa"
q.setup()
q.B(open=["https://www.simplero.com/login"]); time.sleep(6)
q.cef(act="devtools", method="Runtime.disable", params={}); q.cef(act="devtools", method="Runtime.enable", params={}); time.sleep(1.5)
evs = q.cef(act="events").get("events", [])
ctx = sorted({(e["params"]["context"].get("origin"), e["params"]["context"].get("name")) for e in evs
              if isinstance(e, dict) and e.get("method") == "Runtime.executionContextCreated" and "chrome-extension" in (e["params"]["context"].get("origin") or "")})
print("EXTENSION content script contexts on simplero.com/login:", ctx)
print("ID matches the store's:", any(ID in (o or "") for o, _ in ctx))
log = open(f"{C}/data/cef/cef.log").read() if os.path.exists(f"{C}/data/cef/cef.log") else ""
print("native host manifest missing lines:", sum("Can't find manifest for native messaging host" in l for l in log.splitlines()))
print("native host lines:", [l[-160:] for l in log.splitlines() if "native" in l.lower()][-6:])
nmh = f"{C}/data/cef/NativeMessagingHosts"
print("NMH folder:", os.listdir(nmh) if os.path.isdir(nmh) else "none")
for f in (os.listdir(nmh) if os.path.isdir(nmh) else []):
    m = json.load(open(f"{nmh}/{f}")); print("  ", f, m.get("path"), m.get("allowed_origins"))
r = q.cef(act="onepassword"); time.sleep(6)
print("POPUP:", r.get("onepassword"), q.cef(act="state").get("onepassword"))
t = q.cef(act="onepassword_eval", js="document.body ? document.body.innerText.slice(0, 400) : ''").get("result")
print("POPUP text:", repr(t))
r = q.cef(act="onepassword_shot")
if r.get("png"): open("/tmp/cefqa-1password-popup.png", "wb").write(base64.b64decode(r["png"])); print("  picture: /tmp/cefqa-1password-popup.png")
pid = open(f"{C}/pid").read().strip()
tree = subprocess.run(["ps", "-axo", "pid,ppid,command"], capture_output=True, text=True).stdout.splitlines()
print("1Password helper processes:", [l[:160] for l in tree if "1Password" in l and ("BrowserSupport" in l or "Browser" in l)])
print("1Password log lines:", subprocess.run("ls -t ~/Library/Group\\ Containers/2BUA8C4S2C.com.1password/Library/Application\\ Support/1Password/Data/logs/*/ 2>/dev/null | head -3", shell=True, capture_output=True, text=True).stdout)
q.cef(act="onepassword")   # closes it
