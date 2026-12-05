'use strict';
// Dev helper: extract the FEED conversion script out of the Swift string
// literal in WebArticleService.swift, so it can be run somewhere real (a
// browser, a DOM harness) instead of only inside a device's WKWebView.
//
// The script is the one in `convertExtract(documents:)` — the batch call
// that turns a feed's entry bodies (and the pages fetched for their full
// text) into markdown. It lives in a Swift string literal, so neither the
// parse check nor the node harnesses can see a typo in it.
//
// Usage: node Scripts/extract-feed-conversion-js.js <out.js> [payload.json]
const fs = require('fs');
const path = require('path');

const REPO = path.join(__dirname, '..');
const SERVICE = path.join(REPO, 'App', 'Sources', 'Services', 'WebArticleService.swift');

const src = fs.readFileSync(SERVICE, 'utf8');

// Every `let js = """` literal in the file; the feed one is the only
// one that talks about DOCS and DOMParser.
const literals = [];
const re = /let js = """\n([\s\S]*?)\n\s*"""/g;
let m;
while ((m = re.exec(src)) !== null) { literals.push(m[1]); }

const body = literals.find(l => l.includes('var DOCS'));
if (!body) {
  console.error('could not find the feed conversion script in WebArticleService.swift');
  process.exit(1);
}

// Swift multi-line literals drop the closing delimiter's indentation.
const lines = body.split('\n');
const indent = Math.min.apply(null, lines.filter(l => l.trim()).map(l => l.length - l.trimStart().length));
let js = lines.map(l => (l.trim() ? l.slice(indent) : l)).join('\n');

// The literal interpolates the JSON payload: replace it with the real
// payload (or a sample one) and the script is runnable as-is.
const payloadPath = process.argv[3];
const payload = payloadPath
  ? fs.readFileSync(payloadPath, 'utf8')
  : JSON.stringify([{ kind: 'body', html: '<p>Hello</p>', base: 'https://example.com/', title: 'T' }]);

js = js.replace('\\(json)', payload);

const out = process.argv[2];
if (!out) {
  console.log(js);
} else {
  fs.writeFileSync(out, js);
  console.error(`wrote ${out} (${js.length} bytes)`);
}
