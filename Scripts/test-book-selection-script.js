'use strict';
// Dev harness for the selection script that rides inside
// BookWebView.selectionScript (App/Sources/Views/BookWebView.swift).
//
// The script is a Swift string literal — ONE source of truth, never copied
// here — so this harness EXTRACTS it and runs it, once per frame, against a
// stand-in for everything it touches: window, document, getSelection, the
// iframe tree (light DOM and open shadow roots), window.postMessage, the
// timers and the webkit.messageHandlers bridge.
//
// What it pins:
//   * a selection in the TOP document is reported at once, in its own
//     viewport;
//   * a SAME-ORIGIN frame places itself through window.frameElement — at
//     once, no message — wherever its iframe sits (foliate's are nested in
//     two open shadow roots);
//   * a CROSS-ORIGIN frame asks its parent, and the TOP window answers. The
//     script used to install its responder only in a window that HAS a
//     parent; both shells are the top document, so no section's request was
//     ever answered and every menu went up at the top of the page;
//   * the responder finds an iframe through open shadow roots;
//   * a frame two levels deep composes both steps;
//   * nobody answers -> the report still goes out, at a zero offset;
//   * a link's press is never intercepted; a selection that arrives after
//     the contextmenu event is still reported;
//   * the press detector fires for a held touch that ends in a NEW
//     selection, and for nothing else;
//   * both triggers see one selection -> one report.
//
// Not part of the iOS build. Run: node Scripts/test-book-selection-script.js
//
//   node Scripts/test-book-selection-script.js --against OTHER.swift [--expect-misplaced]
//
// runs the frame cases against another copy of the file — e.g.
//   git show <sha>:App/Sources/Views/BookWebView.swift > /tmp/old.swift
// — and prints where each frame's rect landed. --expect-misplaced fails
// unless every FRAME case landed anywhere but where its frame's geometry
// puts it, which is what the script before this fix does.

const vm = require('vm');
const fs = require('fs');
const path = require('path');

const REPO = path.join(__dirname, '..');
const VIEW = path.join(REPO, 'App', 'Sources', 'Views', 'BookWebView.swift');

// ---- the script, extracted from the Swift string literal ----------------
function extractScript(file) {
  const src = fs.readFileSync(file, 'utf8');
  const match = src.match(/let selectionScript: String = #"""\n([\s\S]*?)\n[ \t]*"""#/);
  if (!match) { console.error('could not find selectionScript in ' + file); process.exit(1); }
  return match[1];
}

// The script's own timings, read back off it — a change there moves these.
function timing(script, name, fallback) {
  const match = script.match(new RegExp('var ' + name + ' = ([0-9]+);'));
  return match ? Number(match[1]) : fallback;
}

// The script's look-again window: how long the "is there a selection
// yet?" loop runs before it gives up. It is read off the script, so the
// harness never has to be told what the script does.
let SETTLE_WINDOW_MS = 1000;

// ---- stand-ins -------------------------------------------------------------
// A controllable event loop: postMessage deliveries are queued tasks, the
// timers run on a clock the tests turn by hand. Nothing here is async.
class Loop {
  constructor() {
    this.now = 0;
    this.timers = [];
    this.tasks = [];
    this.seq = 0;
    // The window whose script is running — postMessage's sender.
    this.current = null;
  }
  setTimeout(fn, ms) {
    const id = ++this.seq;
    this.timers.push({ id, at: this.now + ms, fn });
    return id;
  }
  clearTimeout(id) { this.timers = this.timers.filter(t => t.id !== id); }
  enqueue(fn) { this.tasks.push(fn); }
  // Runs exactly one queued task.
  step() { if (this.tasks.length) this.tasks.shift()(); }
  // Delivers every queued task — including the ones they queue.
  drain() { while (this.tasks.length) this.tasks.shift()(); }
  // Runs the timers that fall due within `ms`, delivering between them.
  advance(ms) {
    const until = this.now + ms;
    for (;;) {
      this.timers.sort((a, b) => a.at - b.at);
      const next = this.timers[0];
      if (!next || next.at > until) break;
      this.timers.shift();
      this.now = next.at;
      next.fn();
      this.drain();
    }
    this.now = until;
  }
}

// The nodes the script walks: parentNode, tagName, textContent, shadowRoot,
// and querySelectorAll over the LIGHT DOM of whatever it is called on (a
// document or a shadow root — neither pierces into a shadow root).
class FakeNode {
  constructor(kind, text) {
    const roots = { '#document': 9, '#shadow': 11 };
    this.nodeType = kind === '#text' ? 3 : (Object.prototype.hasOwnProperty.call(roots, kind) ? roots[kind] : 1);
    this.tagName = this.nodeType === 1 ? kind.toUpperCase() : undefined;
    this.nodeValue = kind === '#text' ? text : undefined;
    this.parentNode = null;
    this.children = [];
    this.shadowRoot = null;
    this.listeners = {};
  }
  append(child) { child.parentNode = this; this.children.push(child); return child; }
  get textContent() {
    if (this.nodeType === 3) return this.nodeValue;
    return this.children.map(c => c.textContent).join('');
  }
  addEventListener(type, fn) {
    (this.listeners[type] = this.listeners[type] || []).push(fn);
  }
  dispatch(type, event) {
    for (const fn of this.listeners[type] || []) fn(event);
    return event;
  }
  querySelectorAll(selector) {
    const out = [];
    const visit = node => {
      for (const child of node.children) {
        const tag = (child.tagName || '').toLowerCase();
        if (selector === '*' || tag === selector.toLowerCase()) out.push(child);
        visit(child);
      }
    };
    visit(this);
    return out;
  }
}

function makeWindow(loop, native) {
  const document = new FakeNode('#document');
  const win = {
    document,
    // A window is its own parent until a frame says otherwise — the top.
    parent: null,
    frameElement: null,
    selection: null,
    listeners: {},
    webkit: {
      messageHandlers: {
        // What native receives, and from which frame.
        snsel: { postMessage: payload => native.push({ frame: win, payload }) }
      }
    }
  };
  win.parent = win;
  document.defaultView = win;
  win.getSelection = () => win.selection;
  win.addEventListener = (type, fn) => {
    (win.listeners[type] = win.listeners[type] || []).push(fn);
  };
  win.dispatch = (type, event) => {
    for (const fn of win.listeners[type] || []) fn(event);
    return event;
  };
  // postMessage as the browser does it: a task, delivered with the SENDER
  // as event.source. The sender is the window whose script is running.
  win.postMessage = data => {
    const source = loop.current || win;
    const target = win;
    loop.enqueue(() => {
      const previous = loop.current;
      loop.current = target;
      target.dispatch('message', { data, source });
      loop.current = previous;
    });
  };
  return win;
}

// An <iframe> with geometry: `width`/`height` are its layout size,
// `renderedWidth`/`renderedHeight` its size on screen (different only when
// it is transformed), `clientLeft`/`clientTop` its border.
function makeIframe(opts) {
  const frame = new FakeNode('iframe');
  const onScreen = {
    left: opts.left || 0,
    top: opts.top || 0,
    width: opts.renderedWidth === undefined ? (opts.width || 300) : opts.renderedWidth,
    height: opts.renderedHeight === undefined ? (opts.height || 500) : opts.renderedHeight
  };
  frame.offsetWidth = opts.width || 300;
  frame.offsetHeight = opts.height || 500;
  frame.clientLeft = opts.clientLeft || 0;
  frame.clientTop = opts.clientTop || 0;
  frame.getBoundingClientRect = () => {
    const { left, top, width, height } = onScreen;
    return { left, top, width, height, right: left + width, bottom: top + height };
  };
  frame.contentWindow = null;
  return frame;
}

class World {
  constructor() {
    this.loop = new Loop();
    this.native = [];
    this.top = makeWindow(this.loop, this.native);
    // Every window of the world, as it is made — a frame that hangs in no
    // document still has the script.
    this.allWindows = [this.top];
  }

  // Runs the script in `win`, exactly as a user script would land there.
  install(script, win) {
    const loop = this.loop;
    const sandbox = {
      window: win,
      document: win.document,
      setTimeout: (fn, ms) => loop.setTimeout(fn, ms),
      clearTimeout: id => loop.clearTimeout(id),
      Date: { now: () => loop.now }
    };
    vm.createContext(sandbox);
    vm.runInContext(script, sandbox);
  }

  // Every window of the world: the top one and every frame under it.
  windows() { return this.allWindows.slice(); }

  installEverywhere(script) {
    for (const win of this.windows()) this.install(script, win);
  }

  // A frame of `parent`. `sameOrigin` gives the frame its frameElement (the
  // one thing a cross-origin frame cannot have). `hosts` nests the iframe in
  // one open shadow root per host, the first in the parent's document — the
  // foliate paginator's shape. `attached: false` leaves it in no document.
  frame(parent, opts = {}) {
    const frame = makeIframe(opts);
    const win = makeWindow(this.loop, this.native);
    win.parent = parent;
    win.frameElement = opts.sameOrigin ? frame : null;
    frame.contentWindow = win;
    this.allWindows.push(win);
    if (opts.hosts) {
      let container = parent.document;
      for (let i = 0; i < opts.hosts; i++) {
        const host = new FakeNode('foliate-' + i);
        host.shadowRoot = new FakeNode('#shadow');
        container.append(host);
        container = host.shadowRoot;
      }
      container.append(frame);
    } else if (opts.attached !== false) {
      parent.document.append(frame);
    }
    return { frame, win };
  }

  // A paragraph holding a selection. `link` wraps the paragraph in <a>.
  select(win, opts) {
    const rect = { x: 0, y: 0, w: 40, h: 18, ...(opts.rect || {}) };
    const block = new FakeNode(opts.tag || 'p');
    const container = block.append(new FakeNode('#text', opts.blockText === undefined ? opts.text : opts.blockText));
    if (opts.link) {
      const link = new FakeNode('a');
      link.append(block);
    }
    const range = {
      startContainer: container,
      startOffset: opts.offset || 0,
      getBoundingClientRect: () => {
        const { x, y, w, h } = rect;
        return { left: x, top: y, width: w, height: h, right: x + w, bottom: y + h };
      },
      cloneRange() {
        return {
          node: null,
          end: 0,
          selectNodeContents(node) { this.node = node; },
          setEnd(_container, offset) { this.end = offset; },
          toString() { return this.node.textContent.slice(0, this.end); }
        };
      }
    };
    win.selection = {
      isCollapsed: false,
      rangeCount: 1,
      getRangeAt: () => range,
      toString: () => opts.text
    };
    // A browser fires `selectionchange` when the selection changes, and
    // the script listens for it: that is the event that says "the
    // selection is ready NOW" while a press is held.
    this.emit(win, 'selectionchange', { target: container });
    return win.selection;
  }

  // A passage to aim events at: <p>text</p> in the window's document,
  // wrapped in <a> when `link` is set. Returns its TEXT node and element.
  passage(win, opts = {}) {
    const paragraph = new FakeNode(opts.tag || 'p');
    let element = paragraph;
    if (opts.link) {
      element = new FakeNode('a');
      element.append(paragraph);
    }
    win.document.append(element);
    const text = paragraph.append(new FakeNode('#text', 'The quick brown fox'));
    return { paragraph, element, text };
  }

  contextmenu(win, target) {
    return this.emit(win, 'contextmenu', {
      target,
      defaultPrevented: false,
      preventDefault() { this.defaultPrevented = true; }
    });
  }

  // A touch event. `points` are the fingers on the screen, `changed` the
  // ones this event is about.
  touch(win, type, points, changed, target) {
    const touch = p => ({ clientX: p[0], clientY: p[1] });
    return this.emit(win, type, {
      touches: points.map(touch),
      changedTouches: changed.map(touch),
      target
    });
  }

  emit(win, type, event) {
    const loop = this.loop;
    const previous = loop.current;
    loop.current = win;
    win.document.dispatch(type, event);
    loop.current = previous;
    return event;
  }

  // A message handed to `win` as if `from` had posted it — at once, not as
  // a task.
  deliver(win, from, data) {
    const loop = this.loop;
    const previous = loop.current;
    loop.current = win;
    win.dispatch('message', { data, source: from });
    loop.current = previous;
  }

  // The rect of the n-th report (0-based), or null.
  reported(index = 0) {
    const entry = this.native[index];
    return entry ? entry.payload.rect : null;
  }

  // The full round a frame's report may need: the request travels, the
  // answer travels back, and the timeout runs out if nothing answered.
  // The clock covers the script's whole look-again window, so a case that
  // expects "nothing is left running" really means it.
  settle() {
    this.loop.drain();
    this.loop.advance(SETTLE_WINDOW_MS);
    this.loop.drain();
  }
}

// ---- the frame cases ---------------------------------------------------------
// Each one runs the script in every window of a fresh world, long-presses a
// passage, and returns where the rect landed against where the frame's own
// geometry says it should. The selection's rect, in the frame it was made in:
const SELECTION_RECT = { x: 30, y: 40, w: 60, h: 20 };

function pressIn(script, makeFrame) {
  const world = new World();
  const { win } = makeFrame(world);
  world.installEverywhere(script);
  const p = world.passage(win);
  world.select(win, { text: 'brown fox', rect: SELECTION_RECT });
  world.contextmenu(win, p.text);
  world.settle();
  return world;
}

function caseTopDocument(script) {
  const world = new World();
  world.install(script, world.top);
  const p = world.passage(world.top);
  world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
  const event = world.contextmenu(world.top, p.text);
  world.settle();
  return {
    name: 'the top document (the native pages pipeline)',
    reported: world.reported(),
    expected: SELECTION_RECT,
    prevented: event.defaultPrevented,
    posts: world.native.length
  };
}

function caseCrossOriginUnderTop(script) {
  const world = pressIn(script, w => w.frame(w.top, { left: 0, top: 80, sameOrigin: false }));
  return {
    name: 'a cross-origin frame directly under the top window',
    reported: world.reported(),
    // the iframe sits 80 pt down: 40 + 80
    expected: { x: 30, y: 120, w: 60, h: 20 },
    posts: world.native.length
  };
}

function caseSameOriginInShadowRoots(script) {
  const world = new World();
  const { win } = world.frame(world.top, { left: 12, top: 64, sameOrigin: true, hosts: 2 });
  world.installEverywhere(script);
  const p = world.passage(win);
  world.select(win, { text: 'brown fox', rect: SELECTION_RECT });
  // The posts right after the event, and the messages it queued, tell "at
  // once, no relay" apart from "placed after a round trip".
  const postsBefore = world.native.length;
  world.contextmenu(win, p.text);
  const postedAtOnce = world.native.length - postsBefore === 1;
  const relayed = world.loop.tasks.length > 0;
  world.settle();
  return {
    name: 'a same-origin frame nested in two open shadow roots (foliate)',
    reported: world.reported(),
    // the iframe sits at (12, 64): 30 + 12, 40 + 64
    expected: { x: 42, y: 104, w: 60, h: 20 },
    posts: world.native.length,
    postedAtOnce,
    relayed
  };
}

function caseCrossOriginInShadowRoots(script) {
  const world = pressIn(script, w => w.frame(w.top, { left: 8, top: 24, sameOrigin: false, hosts: 2 }));
  return {
    name: 'a cross-origin frame nested in two open shadow roots',
    reported: world.reported(),
    // the iframe sits at (8, 24): 30 + 8, 40 + 24
    expected: { x: 38, y: 64, w: 60, h: 20 },
    posts: world.native.length
  };
}

function caseTwoLevelsDeep(script) {
  const world = pressIn(script, w => {
    const outer = w.frame(w.top, { left: 0, top: 90, sameOrigin: false });
    return w.frame(outer.win, { left: 10, top: 0, sameOrigin: false });
  });
  return {
    name: 'a cross-origin frame two levels deep',
    reported: world.reported(),
    // the outer iframe is 90 down, the inner 10 across: 30 + 10, 40 + 90
    expected: { x: 40, y: 130, w: 60, h: 20 },
    posts: world.native.length
  };
}

const FRAME_CASES = [
  caseTopDocument, caseCrossOriginUnderTop, caseSameOriginInShadowRoots,
  caseCrossOriginInShadowRoots, caseTwoLevelsDeep
];

// ---- assertions --------------------------------------------------------------
let pass = 0;
let fail = 0;
const show = value => JSON.stringify(value);
function check(label, actual, expected) {
  if (show(actual) === show(expected)) {
    pass++;
    console.log(`  ok  ${label}`);
  } else {
    fail++;
    console.log(`FAIL  ${label}\n  expected: ${show(expected)}\n  actual:   ${show(actual)}`);
  }
}

// ---- the mode that runs the frame cases against another copy -----------------
function against(otherFile, expectMisplaced) {
  const script = extractScript(otherFile);
  let misplaced = 0;
  for (const run of FRAME_CASES) {
    const result = run(script);
    const reported = result.reported;
    const placed = reported && reported.x === result.expected.x && reported.y === result.expected.y;
    // "Unplaced" is a rect still in its frame's own coordinates — the top
    // of the page.
    const unplaced = reported && !placed
      && reported.x === SELECTION_RECT.x && reported.y === SELECTION_RECT.y;
    if (!placed && run !== caseTopDocument) misplaced++;
    console.log(`${placed ? 'placed    ' : unplaced ? 'UNPLACED  ' : 'elsewhere '} ${result.name}: reported ${reported ? `${reported.x},${reported.y}` : 'nothing'} — its frame's geometry says ${result.expected.x},${result.expected.y}`);
  }
  if (expectMisplaced) {
    // The top document has no frame to be misplaced in; it is not counted.
    const frames = FRAME_CASES.length - 1;
    if (misplaced !== frames) {
      console.log(`expected every FRAME case (${frames}) to be misplaced; ${misplaced} were`);
      process.exit(1);
    }
    console.log(`every frame case is misplaced (${misplaced} of ${frames})`);
  }
  process.exit(0);
}

// ---- the harness -------------------------------------------------------------
function main() {
  const script = extractScript(VIEW);
  new vm.Script(script); // syntax — what `node --check` does
  const RELAY_TIMEOUT_MS = timing(script, 'RELAY_TIMEOUT_MS', 150);
  const PRESS_MS = timing(script, 'PRESS_MS', 450);
  SETTLE_WINDOW_MS = timing(script, 'PRESS_SETTLE_WINDOW_MS', 4710);

  // ---- 1. where the menu goes ------------------------------------------------
  console.log('1. where the menu goes');
  for (const run of FRAME_CASES) {
    const result = run(script);
    check(`${result.name}: reported once`, result.posts, 1);
    check(`${result.name}: in the top window's viewport`, result.reported, result.expected);
  }
  {
    const result = caseSameOriginInShadowRoots(script);
    check('same-origin frame: placed at once, inside the event itself', result.postedAtOnce, true);
    check('same-origin frame: no message to the parent', result.relayed, false);
  }
  {
    const result = caseTopDocument(script);
    check("top document: WebKit's callout is suppressed", result.prevented, true);
  }

  // ---- 2. what is reported -----------------------------------------------------
  console.log('2. what is reported');
  {
    const world = new World();
    const { win } = world.frame(world.top, { left: 0, top: 80, sameOrigin: true });
    world.installEverywhere(script);
    const p = world.passage(win);
    world.select(win, { text: 'brown fox', blockText: 'The quick brown fox jumps', offset: 10, rect: SELECTION_RECT });
    world.contextmenu(win, p.text);
    world.settle();
    const payload = world.native[0].payload;
    check('the frame posts, not the top window', world.native[0].frame === win, true);
    check('the selected text', payload.selectedText, 'brown fox');
    check('the block text', payload.blockText, 'The quick brown fox jumps');
    check('the offset inside the block (UTF-16)', payload.blockOffset, 10);
  }

  // ---- 3. the relay's edges ------------------------------------------------------
  console.log('3. the relay');
  {
    // A frame the top window cannot see: nobody answers, and the report
    // still goes out — at a zero offset, once the timeout is up.
    const world = new World();
    const { win } = world.frame(world.top, { left: 0, top: 80, sameOrigin: false, attached: false });
    world.installEverywhere(script);
    const p = world.passage(win);
    world.select(win, { text: 'brown fox', rect: SELECTION_RECT });
    world.contextmenu(win, p.text);
    world.loop.drain();
    check('nobody answers: nothing before the timeout', world.native.length, 0);
    world.loop.advance(RELAY_TIMEOUT_MS - 1);
    check('nobody answers: still nothing just before it', world.native.length, 0);
    world.loop.advance(2);
    check('nobody answers: reported once the timeout is up', world.native.length, 1);
    check('nobody answers: at a zero offset — the wrong place beats none', world.reported(), SELECTION_RECT);
    check('nobody answers: no timer left behind', world.loop.timers.length, 0);
  }
  {
    // A reply that is late (after the timeout) changes nothing that is
    // already out, and does not derail the next report.
    const world = new World();
    const { win } = world.frame(world.top, { left: 0, top: 80, sameOrigin: false, attached: false });
    world.installEverywhere(script);
    const p = world.passage(win);
    world.select(win, { text: 'brown fox', rect: SELECTION_RECT });
    world.contextmenu(win, p.text);
    world.settle();
    world.deliver(win, world.top, { snSel: 'frame-reply', x: 999, y: 999 });
    check('a late reply: no second report', world.native.length, 1);
    world.loop.advance(1000);
    check('a late reply: still none', world.native.length, 1);
    world.select(win, { text: 'lazy dog', rect: { x: 1, y: 2, w: 5, h: 9 } });
    world.contextmenu(win, p.text);
    world.settle();
    check('the next report goes out the same way', world.native.length, 2);
    check('the next report is unplaced too', world.reported(1), { x: 1, y: 2, w: 5, h: 9 });
  }
  {
    // Only our own parent may place us. A sibling's answer arrives while
    // the request is in flight, and is ignored; the parent's is then used.
    const world = new World();
    const { win } = world.frame(world.top, { left: 0, top: 80, sameOrigin: false });
    const sibling = world.frame(world.top, { left: 400, top: 0, sameOrigin: false });
    world.installEverywhere(script);
    const p = world.passage(win);
    world.select(win, { text: 'brown fox', rect: SELECTION_RECT });
    world.contextmenu(win, p.text);
    world.loop.step(); // the request reached the top; its reply is queued, not delivered
    world.deliver(win, sibling.win, { snSel: 'frame-reply', x: 700, y: 700, sx: 1, sy: 1 });
    world.loop.drain();
    check("a sibling's reply is ignored", world.reported(), { x: 30, y: 120, w: 60, h: 20 });
    check('… and reported once', world.native.length, 1);
  }
  {
    // The responder answers only frames it can find, and only while it is
    // itself waiting does a reply mean anything.
    const world = new World();
    world.install(script, world.top);
    const stranger = makeWindow(world.loop, world.native);
    world.deliver(world.top, stranger, { snSel: 'frame-request' });
    check("a stranger's request: no answer queued", world.loop.tasks.length, 0);
    world.deliver(world.top, world.top, { snSel: 'frame-reply', x: 5, y: 5 });
    check('a reply nobody asked for: harmless', world.native.length, 0);
  }
  {
    // A transformed iframe (twice its layout size) and one with a border.
    const world = new World();
    const scaled = world.frame(world.top, {
      left: 10, top: 10, width: 200, height: 300, renderedWidth: 400, renderedHeight: 600, sameOrigin: true
    });
    const bordered = world.frame(world.top, { left: 10, top: 10, clientLeft: 2, clientTop: 3, sameOrigin: true });
    world.installEverywhere(script);
    let p = world.passage(scaled.win);
    world.select(scaled.win, { text: 'brown fox', rect: SELECTION_RECT });
    world.contextmenu(scaled.win, p.text);
    // 10 + 30 * 2, 10 + 40 * 2 — and the rect itself is scaled
    check('a transformed iframe scales the rect and its place', world.reported(), { x: 70, y: 90, w: 120, h: 40 });
    p = world.passage(bordered.win);
    world.select(bordered.win, { text: 'brown fox', rect: SELECTION_RECT });
    world.contextmenu(bordered.win, p.text);
    // 10 + 2 + 30, 10 + 3 + 40
    check("an iframe border is inside the frame's viewport", world.reported(1), { x: 42, y: 53, w: 60, h: 20 });
  }

  // ---- 4. the link's own menu survives --------------------------------------------
  console.log('4. links');
  {
    const world = new World();
    world.install(script, world.top);
    const linked = world.passage(world.top, { link: true });
    const plain = world.passage(world.top);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT, link: true });
    let event = world.contextmenu(world.top, linked.text);
    check('a selection that starts inside a link: never intercepted', event.defaultPrevented, false);
    check('… and never reported', world.native.length, 0);
    // The same selection, pressed somewhere else on the page.
    event = world.contextmenu(world.top, plain.text);
    check('a link selection, pressed elsewhere: not intercepted either', event.defaultPrevented, false);
    world.settle();
    check('… and the look-again loop leaves it alone', world.native.length, 0);
  }
  {
    // A plain selection, and a long press that lands on a LINK: the link
    // menu must survive, selection or no selection.
    const world = new World();
    world.install(script, world.top);
    const linked = world.passage(world.top, { link: true });
    const p = world.passage(world.top);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    const event = world.contextmenu(world.top, linked.text);
    check('a press on a link: not intercepted', event.defaultPrevented, false);
    world.settle();
    check('a press on a link: nothing reported, then or later', world.native.length, 0);
    check('a press on a link: no timer left behind', world.loop.timers.length, 0);
  }
  {
    const world = new World();
    world.install(script, world.top);
    const p = world.passage(world.top);
    world.select(world.top, { text: '   \n ', rect: SELECTION_RECT });
    const event = world.contextmenu(world.top, p.text);
    check('a whitespace-only selection: not intercepted', event.defaultPrevented, false);
    check('a whitespace-only selection: not reported', world.native.length, 0);
    world.settle();
    check('… and the look-again loop finds nothing either', world.native.length, 0);
  }

  // ---- 5. the contextmenu event before the selection --------------------------------
  console.log('5. the event before the selection');
  {
    const world = new World();
    const { win } = world.frame(world.top, { left: 0, top: 80, sameOrigin: true });
    world.installEverywhere(script);
    const p = world.passage(win);
    const event = world.contextmenu(win, p.text); // nothing is selected yet
    check('contextmenu with no selection: not intercepted', event.defaultPrevented, false);
    check('contextmenu with no selection: nothing yet', world.native.length, 0);
    world.loop.advance(100);
    world.select(win, { text: 'brown fox', rect: SELECTION_RECT });
    world.loop.advance(600);
    check('the selection appears 100 ms later: reported', world.native.length, 1);
    check('… where it sits', world.reported(), { x: 30, y: 120, w: 60, h: 20 });
    world.loop.advance(2000);
    check('… once', world.native.length, 1);
    check('… and no timer is left behind', world.loop.timers.length, 0);
  }
  {
    // Nothing appears: the loop gives up and leaves no timer behind.
    const world = new World();
    world.install(script, world.top);
    const p = world.passage(world.top);
    world.contextmenu(world.top, p.text);
    world.settle();
    check('no selection ever: nothing reported', world.native.length, 0);
    check('no selection ever: no timer left behind', world.loop.timers.length, 0);
  }

  // ---- 6. the press detector (no contextmenu at all) ---------------------------------
  console.log('6. the press detector (no contextmenu at all)');
  const FINGER = [[100, 200]];
  // A press in the top document: the finger goes down at 0, a selection
  // appears at `selectAt` (null: none ever), every finger lifts at `upAt`
  // (null: it stays down). `before` is a selection that already exists.
  function press(script, { selectAt = PRESS_MS + 50, upAt = PRESS_MS + 100, text = 'brown fox', before = null, target = null } = {}) {
    const world = new World();
    world.install(script, world.top);
    const p = world.passage(world.top);
    if (before) world.select(world.top, before);
    const where = target ? target(world) : p.text;
    world.touch(world.top, 'touchstart', FINGER, FINGER, where);
    // The events happen in CLOCK order: the finger lifts at `upAt`, the
    // selection appears at `selectAt`, and whichever comes first comes
    // first. (A selection that appears after the finger is gone is not a
    // press — that is the case the tap below pins.)
    const steps = [];
    if (selectAt !== null) {
      steps.push({
        at: selectAt,
        run: () => world.select(world.top, { text, rect: SELECTION_RECT })
      });
    }
    if (upAt !== null) {
      steps.push({
        at: upAt,
        run: () => world.touch(world.top, 'touchend', [], FINGER, where)
      });
    }
    steps.sort((a, b) => a.at - b.at);
    for (const step of steps) {
      world.loop.advance(Math.max(0, step.at - world.loop.now));
      step.run();
    }
    world.loop.advance(3000);
    return world;
  }
  // A world with the script in the top document and a passage to press —
  // the clock still at 0: the test drives the touch itself.
  function pressWorld(script) {
    const world = new World();
    world.install(script, world.top);
    return { world, p: world.passage(world.top) };
  }
  {
    // The case it exists for: no contextmenu ever, the finger held, the
    // system's long press makes the selection, the finger lifts.
    const world = press(script);
    check('a held touch that selects: reported', world.native.length, 1);
    check('… with the selection on it', world.native[0].payload.selectedText, 'brown fox');
    check('… where it sits', world.reported(), SELECTION_RECT);
    check('… and nothing left running', world.loop.timers.length, 0);
  }
  {
    // … and the same in a frame, where it matters.
    const world = new World();
    const { win } = world.frame(world.top, { left: 0, top: 80, sameOrigin: true, hosts: 1 });
    world.installEverywhere(script);
    const p = world.passage(win);
    world.touch(win, 'touchstart', FINGER, FINGER, p.text);
    world.loop.advance(PRESS_MS + 50);
    world.select(win, { text: 'brown fox', rect: SELECTION_RECT });
    world.loop.advance(100);
    world.touch(win, 'touchend', [], FINGER, p.text);
    world.loop.advance(3000);
    check('a held touch in a foliate-shaped frame: reported', world.native.length, 1);
    check('… placed for the webview', world.reported(), { x: 30, y: 120, w: 60, h: 20 });
  }
  check('a tap (up at 200 ms, a selection later): not a press',
    press(script, { upAt: 200, selectAt: 400 }).native.length, 0);
  {
    // A drag: the finger moves past the slop, and the press is over.
    const { world, p } = pressWorld(script);
    world.touch(world.top, 'touchstart', FINGER, FINGER, p.text);
    world.loop.advance(100);
    world.touch(world.top, 'touchmove', [[150, 240]], [[150, 240]], p.text);
    world.loop.advance(100);
    world.touch(world.top, 'touchend', [], [[150, 240]], p.text);
    world.loop.advance(200);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.loop.advance(3000);
    check('a drag (40 px): not a press', world.native.length, 0);
    check('… and its timer is gone', world.loop.timers.length, 0);
  }
  {
    // Two fingers are a pinch.
    const { world, p } = pressWorld(script);
    world.touch(world.top, 'touchstart', FINGER, FINGER, p.text);
    world.loop.advance(100);
    world.touch(world.top, 'touchstart', [[100, 200], [200, 300]], [[200, 300]], p.text);
    world.loop.advance(PRESS_MS);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.loop.advance(3000);
    check('a second finger: not a press', world.native.length, 0);
  }
  {
    // The detector itself may not raise a menu on a link or a picture.
    const linkTarget = world => world.passage(world.top, { link: true }).text;
    const imageTarget = world => { const img = new FakeNode('img'); world.top.document.append(img); return img; };
    check('a finger held on a link: not a press', press(script, { target: linkTarget }).native.length, 0);
    check('a finger held on an image: not a press', press(script, { target: imageTarget }).native.length, 0);
  }
  {
    // SVG reports its tag in lower case — the detector must not care.
    const world = new World();
    world.install(script, world.top);
    const svg = new FakeNode('svg');
    svg.tagName = 'svg';
    world.top.document.append(svg);
    const p = world.passage(world.top);
    world.touch(world.top, 'touchstart', FINGER, FINGER, svg);
    world.loop.advance(PRESS_MS + 50);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.loop.advance(3000);
    check('a finger held on an svg: not a press', world.native.length, 0);
  }
  {
    // A selection that already existed when the finger went down is not
    // news: the detector leaves it alone…
    const old = { text: 'brown fox', rect: SELECTION_RECT };
    check('an old selection, unchanged: not reported again',
      press(script, { before: old, selectAt: null }).native.length, 0);
    // … but one that the press REPLACES is.
    const world = press(script, { before: old, text: 'lazy dog' });
    check('an old selection, replaced by the press: reported', world.native.length, 1);
    check('… the new one', world.native[0].payload.selectedText, 'lazy dog');
  }
  {
    // touchcancel is not the end of a press: WebKit sends it as the system
    // takes the touch over, at the long press itself.
    const { world, p } = pressWorld(script);
    world.touch(world.top, 'touchstart', FINGER, FINGER, p.text);
    world.loop.advance(300);
    world.touch(world.top, 'touchcancel', [], FINGER, p.text);
    world.loop.advance(200);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.loop.advance(3000);
    check('a touch cancelled at 300 ms, a selection at 500: reported', world.native.length, 1);
  }
  {
    // A small drift is still a press.
    const { world, p } = pressWorld(script);
    world.touch(world.top, 'touchstart', FINGER, FINGER, p.text);
    world.loop.advance(100);
    world.touch(world.top, 'touchmove', [[104, 203]], [[104, 203]], p.text);
    world.loop.advance(400);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.loop.advance(3000);
    check('a 5 px drift: still a press', world.native.length, 1);
  }
  {
    // A selection that arrives LATE — after the old watch window had
    // closed — is still reported, because the selection itself says so
    // (`selectionchange`) while the press is held. On a slow device the
    // selection can take seconds to settle, and the reader used to get
    // WebKit's own callout instead of ours.
    const { world, p } = pressWorld(script);
    world.touch(world.top, 'touchstart', FINGER, FINGER, p.text);
    world.loop.advance(2000);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    check('a late selection, while the press is held: reported at once', world.native.length, 1);
    world.loop.advance(3000);
    check('… and only once', world.native.length, 1);
  }
  {
    // A press ON a passage that is ALREADY selected is a deliberate
    // request, and it is reported. The old script skipped every selection
    // that was already there when the finger went down, so the menu came
    // up only the FIRST time on a passage — the reader's "sometimes it is
    // there, sometimes it is not".
    const ON_TEXT = [[50, 50]];   // inside SELECTION_RECT
    const world = new World();
    world.install(script, world.top);
    const p = world.passage(world.top);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.contextmenu(world.top, p.text);        // the first report
    world.loop.advance(1000);                     // … well past the duplicate window
    world.touch(world.top, 'touchstart', ON_TEXT, ON_TEXT, p.text);
    world.loop.advance(PRESS_MS + 50);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.loop.advance(300);
    check('a press on an already-selected passage: reported again', world.native.length, 2);
  }
  {
    // … but a press somewhere ELSE on a page that still carries an old
    // selection is not a request for that selection: it is left alone.
    const world = new World();
    world.install(script, world.top);
    const p = world.passage(world.top);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.touch(world.top, 'touchstart', FINGER, FINGER, p.text);   // far from the selection
    world.loop.advance(PRESS_MS + 50);
    world.loop.advance(3000);
    check('a press away from the old selection: still not reported', world.native.length, 0);
  }

  // ---- 7. both triggers, one selection -------------------------------------------------
  console.log('7. both triggers, one selection');
  {
    // WebKit's event first, then the detector's look.
    const world = new World();
    world.install(script, world.top);
    const p = world.passage(world.top);
    world.touch(world.top, 'touchstart', FINGER, FINGER, p.text);
    world.loop.advance(PRESS_MS + 50);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    const event = world.contextmenu(world.top, p.text);
    check('the event after the press began: intercepted', event.defaultPrevented, true);
    check('… one report', world.native.length, 1);
    world.loop.advance(3000);
    check('… and the detector adds no second', world.native.length, 1);
  }
  {
    // The detector first, WebKit's event after it.
    const world = new World();
    world.install(script, world.top);
    const p = world.passage(world.top);
    world.touch(world.top, 'touchstart', FINGER, FINGER, p.text);
    world.loop.advance(PRESS_MS + 50);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.loop.advance(150); // the detector's next look
    check('the detector reported', world.native.length, 1);
    const event = world.contextmenu(world.top, p.text);
    check('the event after the detector: still intercepted', event.defaultPrevented, true);
    check('… and no second report', world.native.length, 1);
  }
  {
    // The same selection, long-pressed again later, is news again.
    const world = new World();
    world.install(script, world.top);
    const p = world.passage(world.top);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.contextmenu(world.top, p.text);
    world.contextmenu(world.top, p.text);
    check('the same selection twice in one instant: one report', world.native.length, 1);
    world.loop.advance(1000);
    world.contextmenu(world.top, p.text);
    check('the same selection a second later: reported again', world.native.length, 2);
  }

  // ---- 8. injected twice ---------------------------------------------------------------
  console.log('8. injected twice');
  {
    const world = new World();
    world.install(script, world.top);
    world.install(script, world.top);
    const p = world.passage(world.top);
    world.select(world.top, { text: 'brown fox', rect: SELECTION_RECT });
    world.contextmenu(world.top, p.text);
    world.settle();
    check('a second injection adds no second listener', world.native.length, 1);
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
}

const args = process.argv.slice(2);
if (args[0] === '--against') {
  if (!args[1]) {
    console.error('--against needs a path to another BookWebView.swift');
    process.exit(2);
  }
  against(args[1], args.includes('--expect-misplaced'));
} else {
  main();
}
