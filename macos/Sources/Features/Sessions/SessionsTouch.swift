import AppKit
import WebKit

/// Phone (⌘⇧M): the page works as if a finger uses it, as Chrome's touch emulation does
/// (Calvin, 2026-11-30: "in mobile view, use tap interaction").
/// - Over the page the pointer is a round touch mark, not the arrow or the I-beam.
/// - A press and drag scrolls what is under it (with a short fling when you let go); it never
///   selects text. A press that does not move (under 8 points and 500 ms) is a tap: it clicks.
/// - The page sees a touch device: (hover: none) and (pointer: coarse) match, in matchMedia and in
///   its stylesheets (also ones added later); :hover rules apply only to what a finger touched
///   last, as on an iPhone; 'ontouchstart' in window; navigator.maxTouchPoints is 5.
/// - A tap and a drag send touchstart, touchmove and touchend (and touch pointer events) before
///   the mouse events and the click, in the iPhone's order.
/// - A long press (500 ms without moving) makes no click and no menu.
/// - Text fields, text areas and selects keep the mouse, so you can place the caret and pick.
/// - Two-finger scrolling, pinch zoom and the right-click menu stay as they are.
/// The script is in every page and does this only while the tab has the iPhone user agent,
/// which only Phone gives; the tab loads again when Phone goes on or off.
@MainActor
enum TouchMode {
    static func prepare(_ controller: WKUserContentController) {
        let source = script.replacingOccurrences(of: "__CURSOR__", with: cursorURL)
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    /// The touch mark: a gray, half see-through circle, 24 points, with a dark ring and a thin
    /// light ring outside it (so it shows on dark pages too). Drawn at 2× for the CSS cursor.
    static let cursorURL: String = {
        let px = 48
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return "" }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let outer = NSBezierPath(ovalIn: NSRect(x: 2, y: 2, width: 44, height: 44))
        outer.lineWidth = 1.5
        NSColor(white: 1, alpha: 0.7).setStroke()
        outer.stroke()
        let disc = NSBezierPath(ovalIn: NSRect(x: 4, y: 4, width: 40, height: 40))
        NSColor(white: 0.45, alpha: 0.35).setFill()
        disc.fill()
        disc.lineWidth = 3
        NSColor(white: 0.18, alpha: 0.8).setStroke()
        disc.stroke()
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return "" }
        return "data:image/png;base64," + png.base64EncodedString()
    }()

    private static let script = #"""
(() => {
  if (!/\biPhone\b/.test(navigator.userAgent) || window.__sbTouch) return;
  const S = window.__sbTouch = { log: [] };

  // ---- A touch device ----
  try { Object.defineProperty(Navigator.prototype, 'maxTouchPoints', { get: () => 5, configurable: true }); } catch (e) {}
  const kinds = ['touchstart', 'touchmove', 'touchend', 'touchcancel'];
  const handlerProp = (proto) => {
    for (const k of kinds) {
      if (('on' + k) in proto) continue;
      const store = new WeakMap();
      try {
        Object.defineProperty(proto, 'on' + k, {
          configurable: true, enumerable: true,
          get() { return store.get(this) || null; },
          set(fn) {
            const old = store.get(this);
            if (old) this.removeEventListener(k, old);
            if (typeof fn === 'function') { store.set(this, fn); this.addEventListener(k, fn); } else store.delete(this);
          }
        });
      } catch (e) {}
    }
  };
  handlerProp(Window.prototype); handlerProp(Document.prototype); handlerProp(HTMLElement.prototype); handlerProp(SVGElement.prototype);

  const list = (a) => { const l = a.slice(); l.item = (i) => l[i] || null; return l; };
  if (typeof window.Touch !== 'function') {
    window.Touch = class Touch { constructor(init) { Object.assign(this, init || {}); } };
  }
  if (typeof window.TouchEvent !== 'function') {
    window.TouchEvent = class TouchEvent extends UIEvent {
      constructor(type, init) {
        init = init || {};
        super(type, init);
        for (const k of ['touches', 'targetTouches', 'changedTouches']) Object.defineProperty(this, k, { value: list(init[k] || []) });
        for (const k of ['altKey', 'metaKey', 'ctrlKey', 'shiftKey']) Object.defineProperty(this, k, { value: !!init[k] });
      }
    };
  }

  // ---- (hover: none) and (pointer: coarse), in matchMedia and in the stylesheets ----
  // This Mac has hover and a fine pointer, so each test is swapped for one that gives the
  // touch answer: (hover: none) → (hover: hover), which is true here, and so on.
  const swapQ = (q) => String(q).replace(/\(\s*(any-)?(hover|pointer)\s*(?::\s*([a-z-]+)\s*)?\)/gi, (m, any, f, v) => {
    any = any || ''; f = f.toLowerCase(); v = (v || '').toLowerCase();
    if (f === 'hover') {
      if (v === 'none') return '(' + any + 'hover: hover)';
      if (v === 'hover' || v === '') return '(' + any + 'hover: none)';
    } else {
      if (v === 'coarse') return '(' + any + 'pointer: fine)';
      if (v === 'fine') return '(' + any + 'pointer: coarse)';
    }
    return m;
  });
  const realMM = window.matchMedia.bind(window);
  window.matchMedia = function (q) {
    const r = realMM(swapQ(q));
    try { Object.defineProperty(r, 'media', { value: String(q) }); } catch (e) {}
    return r;
  };

  // :hover only on what the finger touched last (an iPhone keeps it after the tap).
  const HOVER = '[data-sb-hover]';
  const done = new WeakSet();
  const fixRules = (rules) => {
    for (const r of Array.from(rules || [])) {
      if (done.has(r)) continue;
      done.add(r);
      try {
        if (typeof CSSMediaRule !== 'undefined' && r instanceof CSSMediaRule) {
          const t = r.media.mediaText, s = swapQ(t);
          if (s !== t) r.media.mediaText = s;
        }
        if (typeof CSSStyleRule !== 'undefined' && r instanceof CSSStyleRule && r.selectorText.indexOf(':hover') >= 0) {
          r.selectorText = r.selectorText.replace(/:hover(?![\w-])/g, HOVER);
        }
        if (typeof CSSImportRule !== 'undefined' && r instanceof CSSImportRule && r.styleSheet) fixSheet(r.styleSheet);
        if (r.cssRules) fixRules(r.cssRules);
      } catch (e) {}
    }
  };
  const fixSheet = (s) => {
    try {
      if (s.ownerNode && s.ownerNode.id === 'sb-touch-style') return;
      if (!done.has(s)) {
        done.add(s);
        const t = s.media && s.media.mediaText, n = t && swapQ(t);
        if (t && n !== t) s.media.mediaText = n;
      }
      fixRules(s.cssRules);
    } catch (e) {}   // another site's stylesheet: its rules cannot be read
  };
  const fixAll = () => {
    for (const s of Array.from(document.styleSheets)) fixSheet(s);
    for (const s of Array.from(document.adoptedStyleSheets || [])) fixSheet(s);
  };
  S.fixAll = fixAll;
  const proto = CSSStyleSheet.prototype;
  const realInsert = proto.insertRule;
  proto.insertRule = function (rule, index) {
    const i = realInsert.apply(this, arguments);
    try { fixRules([this.cssRules[i]]); } catch (e) {}
    return i;
  };
  for (const name of ['replaceSync', 'replace']) {
    const real = proto[name];
    if (!real) continue;
    proto[name] = function () {
      const out = real.apply(this, arguments);
      const fix = () => { done.delete(this); fixSheet(this); };
      if (out && typeof out.then === 'function') return out.then((v) => { fix(); return v; });
      fix();
      return out;
    };
  }
  const styleNode = (n) => n && (n.nodeName === 'STYLE' || n.nodeName === 'LINK' || (n.parentNode && n.parentNode.nodeName === 'STYLE'));
  new MutationObserver((records) => {
    for (const r of records) {
      if (styleNode(r.target) || Array.from(r.addedNodes).some(styleNode)) { fixAll(); return; }
    }
  }).observe(document, { childList: true, subtree: true, characterData: true });
  document.addEventListener('load', (e) => { if (e.target && e.target.nodeName === 'LINK') fixAll(); }, true);
  document.addEventListener('DOMContentLoaded', fixAll);
  window.addEventListener('load', fixAll);

  // The touch mark over the page.
  const mark = document.createElement('style');
  mark.id = 'sb-touch-style';
  mark.textContent = 'html, html *, html *::before, html *::after { cursor: -webkit-image-set(url("__CURSOR__") 2x) 12 12, auto !important; } html { -webkit-tap-highlight-color: transparent; }';
  (document.head || document.documentElement).appendChild(mark);

  // ---- The finger: real mouse events become touches ----
  // Only the real mouse becomes a finger: events a page makes itself (el.click()) and ours pass.
  let synth = 0;
  const fire = (t, ev) => { synth++; try { return t.dispatchEvent(ev); } finally { synth--; } };
  const at = (x, y) => ({ clientX: x, clientY: y, screenX: x + (window.screenX || 0), screenY: y + (window.screenY || 0) });
  const mouse = (type, x, y, related) => new MouseEvent(type, Object.assign({
    bubbles: !/enter|leave/.test(type), cancelable: !/enter|leave/.test(type), composed: true, view: window,
    button: 0, buttons: type === 'mousedown' ? 1 : 0, detail: /click|down|up/.test(type) ? 1 : 0, relatedTarget: related || null
  }, at(x, y)));
  const ptr = (type, x, y) => new PointerEvent(type, Object.assign({
    bubbles: !/enter|leave/.test(type), cancelable: !/enter|leave/.test(type), composed: true, view: window,
    pointerId: 2, pointerType: 'touch', isPrimary: true, width: 22, height: 22,
    pressure: /down|move/.test(type) ? 0.5 : 0, button: /move/.test(type) ? -1 : 0, buttons: /up|out|leave/.test(type) ? 0 : 1
  }, at(x, y)));
  const touchOf = (t, x, y) => new window.Touch(Object.assign({
    identifier: 1, target: t, pageX: x + window.scrollX, pageY: y + window.scrollY, radiusX: 11, radiusY: 11, rotationAngle: 0, force: 1
  }, at(x, y)));
  const tev = (type, t, x, y) => {
    const one = touchOf(t, x, y), on = type === 'touchend' || type === 'touchcancel' ? [] : [one];
    return new window.TouchEvent(type, { bubbles: true, cancelable: true, composed: true, view: window, touches: on, targetTouches: on, changedTouches: [one] });
  };
  const note = (s) => { S.log.push(s); if (S.log.length > 200) S.log.shift(); };

  const field = (el) => el && el.closest && el.closest('input, textarea, select, option, [contenteditable=""], [contenteditable="true"]');
  const setHover = (el) => {
    for (const o of Array.from(document.querySelectorAll(HOVER))) o.removeAttribute('data-sb-hover');
    for (let e = el; e && e.nodeType === 1; e = e.parentElement) e.setAttribute('data-sb-hover', '');
  };
  const scrollerFor = (el, dx, dy) => {
    const vertical = Math.abs(dy) >= Math.abs(dx);
    for (let e = el; e && e !== document.documentElement && e !== document.body; e = e.parentElement) {
      const cs = getComputedStyle(e);
      const ov = vertical ? cs.overflowY : cs.overflowX;
      if (/(auto|scroll|overlay)/.test(ov) && (vertical ? e.scrollHeight > e.clientHeight : e.scrollWidth > e.clientWidth)) return e;
    }
    return document.scrollingElement || document.documentElement;
  };

  let native = false, passClick = false, down = null, fling = 0, lastMouseTarget = null;
  const stop = (e) => { e.stopImmediatePropagation(); };
  const block = (e) => { e.preventDefault(); e.stopImmediatePropagation(); };

  window.addEventListener('pointerdown', (e) => {
    if (!e.isTrusted || synth || e.pointerType !== 'mouse' || e.button !== 0) return;
    native = !!field(e.target);
    if (!native) stop(e);
  }, true);
  window.addEventListener('mousedown', (e) => {
    if (!e.isTrusted || synth || e.button !== 0) return;
    if (native || field(e.target)) { native = true; return; }
    block(e);
    clearTimeout(fling);
    const t = e.target, x = e.clientX, y = e.clientY;
    down = { t, x, y, lx: x, ly: y, pts: [], moved: false, long: false, prevented: false, scroller: null };
    down.timer = setTimeout(() => { if (down && !down.moved) { down.long = true; note('longpress'); } }, 500);
    setHover(t);
    for (const k of ['pointerover', 'pointerenter', 'pointerdown']) fire(t, ptr(k, x, y));
    if (!fire(t, tev('touchstart', t, x, y))) down.prevented = true;
    note('touchstart');
  }, true);
  window.addEventListener('mousemove', (e) => {
    if (!e.isTrusted || synth) return;
    if (native) return;
    stop(e);   // no hover from the mouse
    if (!down) return;
    const x = e.clientX, y = e.clientY;
    if (!down.moved && Math.hypot(x - down.x, y - down.y) > 8) {
      down.moved = true;
      clearTimeout(down.timer);
      down.scroller = scrollerFor(down.t, x - down.x, y - down.y);
    }
    if (!down.moved) return;
    fire(down.t, ptr('pointermove', x, y));
    const ok = fire(down.t, tev('touchmove', down.t, x, y));
    // The time of the mouse event itself (when the system made it), not when the page got it.
    const dx = x - down.lx, dy = y - down.ly, now = e.timeStamp || performance.now();
    if (ok && !down.prevented && down.scroller) {
      down.scroller.scrollLeft -= dx;
      down.scroller.scrollTop -= dy;
    }
    down.pts.push([x, y, now]);
    while (down.pts.length > 2 && now - down.pts[0][2] > 150) down.pts.shift();
    down.lx = x; down.ly = y;
  }, true);
  window.addEventListener('pointerup', (e) => {
    if (!e.isTrusted || synth || e.pointerType !== 'mouse' || e.button !== 0) return;
    if (!native) stop(e);
  }, true);
  window.addEventListener('mouseup', (e) => {
    if (!e.isTrusted || synth || e.button !== 0) return;
    if (native) { native = false; passClick = true; return; }
    block(e);
    const d = down; down = null;
    if (!d) return;
    clearTimeout(d.timer);
    // The speed of the last 150 ms of the drag (none when the finger stood still before it let go).
    d.vx = 0; d.vy = 0;
    const p0 = d.pts[0], p1 = d.pts[d.pts.length - 1], tUp = e.timeStamp || performance.now();
    if (p0 && p1 && p1 !== p0 && tUp - p1[2] < 150) {
      const span = Math.max(8, p1[2] - p0[2]);
      const cap = (v) => Math.max(-4, Math.min(4, v));   // at most 4 points per ms
      d.vx = cap((p1[0] - p0[0]) / span); d.vy = cap((p1[1] - p0[1]) / span);
    }
    S.lastFling = [d.vx, d.vy, d.pts.length];
    const t = d.t, x = e.clientX, y = e.clientY;
    for (const k of ['pointerup', 'pointerout', 'pointerleave']) fire(t, ptr(k, x, y));
    const endOK = fire(t, tev('touchend', t, x, y));
    note('touchend');
    if (!d.moved && !d.long && !d.prevented && endOK) {
      // A tap: the mouse events and the click, as an iPhone sends them after the touch.
      const a = document.activeElement;
      if (a && a !== document.body && field(a) && !a.contains(t)) a.blur();
      if (lastMouseTarget !== t) {
        if (lastMouseTarget && lastMouseTarget.isConnected) fire(lastMouseTarget, mouse('mouseout', x, y, t));
        fire(t, mouse('mouseover', x, y, lastMouseTarget));
        fire(t, mouse('mouseenter', x, y, lastMouseTarget));
        lastMouseTarget = t;
      }
      fire(t, mouse('mousemove', x, y));
      if (fire(t, mouse('mousedown', x, y))) {
        const f = t.closest && t.closest('a[href], button, [tabindex]');
        if (f && f.matches('[tabindex]') && typeof f.focus === 'function') f.focus({ preventScroll: true });
      }
      fire(t, mouse('mouseup', x, y));
      fire(t, mouse('click', x, y));
      note('click');
    } else if (d.moved && d.scroller && !d.prevented && (Math.abs(d.vx) > 0.1 || Math.abs(d.vy) > 0.1)) {
      // A short fling after the drag.
      let vx = d.vx, vy = d.vy, last = performance.now();
      const el = d.scroller;
      // A 16 ms timer, not animation frames: those stop while the page is not on screen.
      const step = () => {
        const now = performance.now(), dt = Math.min(32, now - last); last = now;
        el.scrollLeft -= vx * dt; el.scrollTop -= vy * dt;
        vx *= Math.pow(0.95, dt / 16); vy *= Math.pow(0.95, dt / 16);
        if (Math.abs(vx) > 0.02 || Math.abs(vy) > 0.02) fling = setTimeout(step, 16);
      };
      fling = setTimeout(step, 16);
    }
  }, true);
  window.addEventListener('click', (e) => {
    if (!e.isTrusted || synth || e.button !== 0) return;
    if (passClick) { passClick = false; return; }
    block(e);   // the real click: the tap made its own
  }, true);
  for (const k of ['dblclick', 'mouseover', 'mouseout', 'mouseenter', 'mouseleave', 'pointerover', 'pointerout', 'pointerenter', 'pointerleave', 'pointermove']) {
    window.addEventListener(k, (e) => {
      if (!e.isTrusted || synth || native) return;
      if (k.startsWith('pointer') && e.pointerType !== 'mouse') return;
      if (k === 'dblclick') block(e); else stop(e);
    }, true);
  }
  for (const k of ['selectstart', 'dragstart']) {
    window.addEventListener(k, (e) => { if (e.isTrusted && !synth && down) block(e); }, true);
  }
  window.addEventListener('blur', () => { if (down) { clearTimeout(down.timer); down = null; } });
})();
"""#
}
