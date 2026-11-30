// Switchboard × CEF spike (step 1): Chromium in a session browser tab.
//
// A small dylib (libsbcef.dylib in Contents/Frameworks) with a plain C API, so the Swift app needs
// no bridging header and no link to CEF: SessionsCEF.swift dlopens it only when
// SWITCHBOARD_BROWSER_ENGINE=chrome. It loads "Chromium Embedded Framework.framework" itself.
//
// Event loop: CEF's UI thread is the main thread (no multi_threaded_message_loop on macOS), with
// external_message_pump: CEF tells us when it wants work (OnScheduleMessagePumpWork) and we call
// CefDoMessageLoopWork on the main queue, plus a 30 Hz safety timer in the common run loop modes.
// NSApplication gets the CefAppProtocol methods (isHandlingSendEvent / setHandlingSendEvent:) and a
// sendEvent: wrapper at run time, on the NSApplication class itself, so Ghostty's app class and
// its KVO observers stay as they are.

#import <Cocoa/Cocoa.h>
#include <objc/runtime.h>
#include <mach-o/dyld.h>
#include <crt_externs.h>
#include <string>
#include <vector>

#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_parser.h"
#include "include/wrapper/cef_library_loader.h"

extern "C" {
typedef void (*sbcef_event_cb)(void* ctx, int event, const char* text, int flags);
typedef void (*sbcef_result_cb)(void* ctx, int ok, const char* json);
}

// Events to Swift.
enum { EV_ADDRESS = 1, EV_TITLE = 2, EV_LOADING = 3, EV_ERROR = 4, EV_CRASH = 5, EV_CREATED = 6, EV_CLOSED = 7 };

// MARK: - NSApplication: CefAppProtocol at run time

static BOOL gHandlingSendEvent = NO;
static IMP gOrigSendEvent = nullptr;

static BOOL sb_isHandlingSendEvent(id, SEL) { return gHandlingSendEvent; }
static void sb_setHandlingSendEvent(id, SEL, BOOL v) { gHandlingSendEvent = v; }
static void sb_sendEvent(id self, SEL cmd, NSEvent* e) {
  BOOL was = gHandlingSendEvent;
  gHandlingSendEvent = YES;
  ((void (*)(id, SEL, NSEvent*))gOrigSendEvent)(self, cmd, e);
  gHandlingSendEvent = was;
}

static void adoptCefAppProtocol() {
  Class c = [NSApplication class];
  class_addMethod(c, @selector(isHandlingSendEvent), (IMP)sb_isHandlingSendEvent, "c@:");
  class_addMethod(c, @selector(setHandlingSendEvent:), (IMP)sb_setHandlingSendEvent, "v@:c");
  Method m = class_getInstanceMethod(c, @selector(sendEvent:));
  gOrigSendEvent = method_setImplementation(m, (IMP)sb_sendEvent);
  class_addProtocol(c, @protocol(CrAppProtocol));
  class_addProtocol(c, @protocol(CrAppControlProtocol));
  class_addProtocol(c, @protocol(CefAppProtocol));
}

// MARK: - Message pump

static bool gStarted = false;
static bool gInWork = false;
static bool gShuttingDown = false;
static NSTimer* gTimer = nil;

static void doWork() {
  if (!gStarted || gShuttingDown) return;
  if (gInWork) return;  // a nested run loop inside CEF (menu, modal): CEF pumps it itself
  gInWork = true;
  CefDoMessageLoopWork();
  gInWork = false;
}

class SBApp : public CefApp, public CefBrowserProcessHandler {
 public:
  std::vector<std::pair<std::string, std::string>> switches;
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
  void OnBeforeCommandLineProcessing(const CefString& type, CefRefPtr<CefCommandLine> cl) override {
    if (!type.empty()) return;
    for (auto& s : switches) {
      if (s.second.empty()) cl->AppendSwitch(s.first);
      else cl->AppendSwitchWithValue(s.first, s.second);
    }
  }
  void OnScheduleMessagePumpWork(int64_t delay_ms) override {
    // Not dispatch_async to the main queue: CEF can run a nested loop inside CefDoMessageLoopWork
    // (a context menu), and a nested loop inside a main-queue block holds the whole main queue
    // (Switchboard's API, its own async work) until it ends. A run loop block in the common modes
    // runs in modal and menu tracking loops too, and holds nothing.
    int64_t d = delay_ms < 0 ? 0 : (delay_ms > 1000 / 30 ? 1000 / 30 : delay_ms);
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
      if (d == 0) { doWork(); return; }
      NSTimer* t = [NSTimer timerWithTimeInterval:d / 1000.0 repeats:NO block:^(NSTimer*) { doWork(); }];
      [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
  }
  IMPLEMENT_REFCOUNTING(SBApp);
};
static CefRefPtr<SBApp> gApp;

// MARK: - One browser

@class SBCefHostView;
static std::vector<CefRefPtr<CefBrowser>> gBrowsers;
static int gDoCloseCalls = 0;

class SBClient : public CefClient, public CefLifeSpanHandler, public CefDisplayHandler, public CefLoadHandler,
                 public CefRequestHandler, public CefDevToolsMessageObserver {
 public:
  __weak SBCefHostView* host = nil;
  sbcef_event_cb cb = nullptr;
  void* ctx = nullptr;
  CefRefPtr<CefBrowser> browser;
  CefRefPtr<CefRegistration> devtoolsReg;
  struct Pending { int id; sbcef_result_cb cb; void* ctx; };
  std::vector<Pending> pending;
  int nextId = 1000;
  std::string pendingURL;
  std::vector<std::string> events;  // DevTools protocol events, for checks (last 300)

  void emit(int ev, const std::string& text, int flags) { if (cb) cb(ctx, ev, text.c_str(), flags); }

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> b) override {
    if (browser) return;  // DevTools windows use their own client
    browser = b;
    gBrowsers.push_back(b);
    devtoolsReg = b->GetHost()->AddDevToolsMessageObserver(this);
    if (!pendingURL.empty()) { b->GetMainFrame()->LoadURL(pendingURL); pendingURL.clear(); }
    emit(EV_CREATED, "", 0);
  }
  // false here would make CEF send performClose: to the browser's top-level window: closing a tab
  // would close the whole Switchboard window. true, and the browser's view leaves its parent,
  // which ends the browser (OnBeforeClose follows).
  bool DoClose(CefRefPtr<CefBrowser> b) override {
    gDoCloseCalls++;
    NSView* v = (__bridge NSView*)b->GetHost()->GetWindowHandle();
    [v removeFromSuperview];
    return true;
  }
  void OnBeforeClose(CefRefPtr<CefBrowser> b) override {
    for (auto it = gBrowsers.begin(); it != gBrowsers.end(); ++it)
      if ((*it)->IsSame(b)) { gBrowsers.erase(it); break; }
    if (browser && browser->IsSame(b)) { devtoolsReg = nullptr; browser = nullptr; emit(EV_CLOSED, "", 0); }
  }
  // target=_blank and window.open: the same tab loads it (step 1 has one tab).
  bool OnBeforePopup(CefRefPtr<CefBrowser> b, CefRefPtr<CefFrame>, int, const CefString& url, const CefString&,
                     WindowOpenDisposition, bool, const CefPopupFeatures&, CefWindowInfo&, CefRefPtr<CefClient>&,
                     CefBrowserSettings&, CefRefPtr<CefDictionaryValue>&, bool*) override {
    b->GetMainFrame()->LoadURL(url);
    return true;
  }
  void OnAddressChange(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> f, const CefString& url) override {
    if (f->IsMain()) emit(EV_ADDRESS, url.ToString(), 0);
  }
  void OnTitleChange(CefRefPtr<CefBrowser>, const CefString& title) override { emit(EV_TITLE, title.ToString(), 0); }
  void OnLoadingStateChange(CefRefPtr<CefBrowser>, bool loading, bool back, bool fwd) override {
    emit(EV_LOADING, "", (loading ? 1 : 0) | (back ? 2 : 0) | (fwd ? 4 : 0));
  }
  void OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> f, ErrorCode code, const CefString& text,
                   const CefString& url) override {
    if (f->IsMain() && code != ERR_ABORTED) emit(EV_ERROR, url.ToString() + " " + text.ToString(), (int)code);
  }
  void OnRenderProcessTerminated(CefRefPtr<CefBrowser>, TerminationStatus status, int code,
                                 const CefString& text) override {
    emit(EV_CRASH, text.ToString(), (int)status);
  }
  void OnDevToolsMethodResult(CefRefPtr<CefBrowser>, int id, bool ok, const void* result, size_t size) override {
    for (auto it = pending.begin(); it != pending.end(); ++it) {
      if (it->id != id) continue;
      std::string s(result ? (const char*)result : "", result ? size : 0);
      auto p = *it;
      pending.erase(it);
      if (p.cb) p.cb(p.ctx, ok ? 1 : 0, s.c_str());
      return;
    }
  }
  void OnDevToolsEvent(CefRefPtr<CefBrowser>, const CefString& method, const void* params, size_t size) override {
    std::string p(params ? (const char*)params : "", params ? (size > 4000 ? 4000 : size) : 0);
    events.push_back("{\"method\":\"" + method.ToString() + "\",\"params\":" + (p.empty() || size > 4000 ? "null" : p) + "}");
    if (events.size() > 300) events.erase(events.begin());
  }
  IMPLEMENT_REFCOUNTING(SBClient);
};

// The view the Swift side places in the layout. The browser's own NSView is its only subview.
@interface SBCefHostView : NSView
@property(nonatomic) CefRefPtr<SBClient> client;
@property(nonatomic, copy) NSString* firstURL;
@property(nonatomic) BOOL created;
@end

@implementation SBCefHostView
- (BOOL)isFlipped { return YES; }
- (void)createBrowserIfNeeded {
  if (self.created || !gStarted) return;
  self.created = YES;
  NSRect b = self.bounds;
  CefWindowInfo info;
  info.SetAsChild((__bridge void*)self, CefRect(0, 0, (int)MAX(1, b.size.width), (int)MAX(1, b.size.height)));
  CefBrowserSettings settings;
  CefBrowserHost::CreateBrowser(info, self.client, self.firstURL.length ? self.firstURL.UTF8String : "about:blank",
                                settings, nullptr, nullptr);
}
- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  if (self.window) [self createBrowserIfNeeded];
}
- (void)layout {
  [super layout];
  for (NSView* v in self.subviews) v.frame = self.bounds;
}
- (void)resizeSubviewsWithOldSize:(NSSize)old {
  for (NSView* v in self.subviews) v.frame = self.bounds;
}
@end

// MARK: - C API

static std::string dataRoot;

extern "C" {

/// Load the framework and start CEF. cache_root: a folder of its own (cookies, cache, logins).
/// switches: "name=value\nname\n…" extra Chromium switches. Returns 1 when CEF runs.
__attribute__((visibility("default"))) int sbcef_start(const char* cache_root, const char* switches) {
  if (gStarted) return 1;
  NSString* fw = [[NSBundle mainBundle].privateFrameworksPath stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
  NSString* lib = [fw stringByAppendingPathComponent:@"Chromium Embedded Framework"];
  if (!cef_load_library(lib.fileSystemRepresentation)) { NSLog(@"sbcef: could not load %@", lib); return 0; }
  adoptCefAppProtocol();

  gApp = new SBApp();
  std::string sw = switches ? switches : "";
  size_t pos = 0;
  while (pos < sw.size()) {
    size_t nl = sw.find('\n', pos);
    std::string line = sw.substr(pos, nl == std::string::npos ? std::string::npos : nl - pos);
    pos = nl == std::string::npos ? sw.size() : nl + 1;
    if (line.empty()) continue;
    size_t eq = line.find('=');
    if (eq == std::string::npos) gApp->switches.push_back({line, ""});
    else gApp->switches.push_back({line.substr(0, eq), line.substr(eq + 1)});
  }

  dataRoot = cache_root ? cache_root : "";
  CefMainArgs args(*_NSGetArgc(), *_NSGetArgv());
  CefSettings s;
  s.no_sandbox = true;
  s.external_message_pump = true;
  s.multi_threaded_message_loop = false;
  NSString* helper = [[NSBundle mainBundle].privateFrameworksPath stringByAppendingPathComponent:@"Switchboard Helper.app/Contents/MacOS/Switchboard Helper"];
  CefString(&s.browser_subprocess_path) = helper.UTF8String;
  CefString(&s.framework_dir_path) = fw.UTF8String;
  CefString(&s.main_bundle_path) = [NSBundle mainBundle].bundlePath.UTF8String;
  CefString(&s.root_cache_path) = dataRoot;
  CefString(&s.cache_path) = dataRoot + "/Default";
  s.persist_session_cookies = true;
  CefString(&s.log_file) = dataRoot + "/cef.log";
  s.log_severity = LOGSEVERITY_WARNING;
  if (!CefInitialize(args, s, gApp.get(), nullptr)) { NSLog(@"sbcef: CefInitialize failed"); return 0; }
  gStarted = true;
  gTimer = [NSTimer timerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer*) { doWork(); }];
  [[NSRunLoop mainRunLoop] addTimer:gTimer forMode:NSRunLoopCommonModes];
  return 1;
}

/// A browser view (an NSView, retained: the caller releases it). It creates its browser when it
/// first joins a window.
__attribute__((visibility("default"))) void* sbcef_view_new(const char* url, sbcef_event_cb cb, void* ctx) {
  SBCefHostView* v = [[SBCefHostView alloc] initWithFrame:NSMakeRect(0, 0, 400, 400)];
  CefRefPtr<SBClient> c = new SBClient();
  c->host = v;
  c->cb = cb;
  c->ctx = ctx;
  v.client = c;
  v.firstURL = url ? @(url) : @"about:blank";
  return (__bridge_retained void*)v;
}

static CefRefPtr<SBClient> clientOf(void* view) { return view ? ((__bridge SBCefHostView*)view).client : nullptr; }

__attribute__((visibility("default"))) void sbcef_view_load(void* view, const char* url) {
  auto c = clientOf(view);
  if (!c) return;
  SBCefHostView* v = (__bridge SBCefHostView*)view;
  if (c->browser) c->browser->GetMainFrame()->LoadURL(url);
  else if (v.created) c->pendingURL = url;
  else v.firstURL = @(url);
}

/// 0 back, 1 forward, 2 reload, 3 stop, 4 DevTools window, 5 close DevTools, 6 reload ignoring cache,
/// 7 close the browser, 8 give the page the keyboard focus.
__attribute__((visibility("default"))) void sbcef_view_cmd(void* view, int cmd) {
  auto c = clientOf(view);
  if (!c || !c->browser) return;
  auto b = c->browser;
  switch (cmd) {
    case 0: b->GoBack(); break;
    case 1: b->GoForward(); break;
    case 2: b->Reload(); break;
    case 3: b->StopLoad(); break;
    case 4: {
      CefWindowInfo wi;
      CefBrowserSettings bs;
      b->GetHost()->ShowDevTools(wi, nullptr, bs, CefPoint());
      break;
    }
    case 5: b->GetHost()->CloseDevTools(); break;
    case 6: b->ReloadIgnoreCache(); break;
    case 7: b->GetHost()->CloseBrowser(true); break;
    case 8: b->GetHost()->SetFocus(true); break;
  }
}

/// Bits: 1 has a browser, 2 DevTools open, 4 loading, 8 can go back, 16 can go forward.
__attribute__((visibility("default"))) int sbcef_view_state(void* view) {
  auto c = clientOf(view);
  if (!c || !c->browser) return 0;
  auto b = c->browser;
  return 1 | (b->GetHost()->HasDevTools() ? 2 : 0) | (b->IsLoading() ? 4 : 0) | (b->CanGoBack() ? 8 : 0) |
         (b->CanGoForward() ? 16 : 0);
}

/// A DevTools protocol method on the page (Emulation.*, Page.captureScreenshot, Runtime.evaluate …).
/// params: a JSON object or NULL. The result JSON comes back on the main thread.
__attribute__((visibility("default"))) int sbcef_view_devtools(void* view, const char* method, const char* params,
                                                               sbcef_result_cb cb, void* ctx) {
  auto c = clientOf(view);
  if (!c || !c->browser) return 0;
  CefRefPtr<CefDictionaryValue> dict;
  if (params && *params) {
    CefRefPtr<CefValue> v = CefParseJSON(CefString(params), JSON_PARSER_RFC);
    if (v && v->GetType() == VTYPE_DICTIONARY) dict = v->GetDictionary();
  }
  int id = c->nextId++;
  c->pending.push_back({id, cb, ctx});
  int got = c->browser->GetHost()->ExecuteDevToolsMethod(id, method, dict);
  if (!got) { c->pending.pop_back(); return 0; }
  return got;
}

/// DevTools events since the last call, one JSON object per line (the caller frees it).
__attribute__((visibility("default"))) char* sbcef_view_events(void* view) {
  auto c = clientOf(view);
  std::string out;
  if (c) { for (auto& e : c->events) { out += e; out += "\n"; } c->events.clear(); }
  return strdup(out.c_str());
}

/// The renderer process of the page (for checks: its PID, from the DevTools-free side).
__attribute__((visibility("default"))) int sbcef_browser_count(void) { return (int)gBrowsers.size(); }

/// Before the app quits: close every browser, let CEF finish, shut it down (at most ~2 s).
__attribute__((visibility("default"))) void sbcef_shutdown(void) {
  if (!gStarted) return;
  std::string views;
  for (auto& b : std::vector<CefRefPtr<CefBrowser>>(gBrowsers)) {
    NSView* v = (__bridge NSView*)b->GetHost()->GetWindowHandle();
    views += v ? (v.window ? "in-window " : (v.superview ? "no-window " : "no-parent ")) : "no-view ";
    b->GetHost()->CloseBrowser(true);
  }
  NSDate* until = [NSDate dateWithTimeIntervalSinceNow:2.0];
  while (!gBrowsers.empty() && [until timeIntervalSinceNow] > 0) {
    @autoreleasepool {  // the browsers' views go away when the pool drains
      CefDoMessageLoopWork();
      // Chromium tears its views down from run loop work (timers, the main queue): run it a moment.
      [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
  }
  size_t left = gBrowsers.size();
  NSDate* t0 = [NSDate date];
  gShuttingDown = true;
  [gTimer invalidate];
  gTimer = nil;
  CefShutdown();
  gStarted = false;
  // For checks: how the shutdown went.
  NSString* line = [NSString stringWithFormat:@"%@ shutdown: views %s; DoClose calls %d; %zu browsers still open after closing, CefShutdown took %.0f ms\n",
                    [NSDate date], views.c_str(), gDoCloseCalls, left, -[t0 timeIntervalSinceNow] * 1000];
  NSString* path = [NSString stringWithFormat:@"%s/shutdown.log", dataRoot.c_str()];
  NSFileHandle* h = [NSFileHandle fileHandleForWritingAtPath:path];
  if (!h) { [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil]; h = [NSFileHandle fileHandleForWritingAtPath:path]; }
  [h seekToEndOfFile];
  [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
  [h closeFile];
}

}  // extern "C"
