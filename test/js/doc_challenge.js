'use strict';

// Server and browser render the same text (the doc challenge of 2026-12-17).
//   node doc_challenge.js <pages.json> <runtime/dist> <path> [spec]
// Loads the page the server rendered and prints, for each watched element, its text as the server sent it, after the
// islands hydrated, and after an action: {"texts": {selector: [server, hydrated, after]}, "errors": [...]}.
// spec (JSON, optional): {"watch": [selectors], "action": {"selector": ..., "type": "click" | "submit"}}; a selector's
// text is that of all the elements it matches, joined with |. Without a spec, every element with an id is watched and
// the action is a click on #bump (which changes the state and puts it back, so every binding is computed again).

const fs = require('fs');
const path = require('path');
const { installBrowser, settle } = require('./fake-browser.js');

const [pagesFile, dist, url, specJson] = process.argv.slice(2);
const pages = JSON.parse(fs.readFileSync(pagesFile, 'utf8'));
const runtime = path.join(path.resolve(dist), 'lyn.js');
const spec = specJson ? JSON.parse(specJson) : {};

async function main() {
  const b = installBrowser(pages, url);
  const errors = [];
  console.error = (...args) => errors.push(args.map(String).join(' '));
  console.warn = console.error;
  const watch = spec.watch || b.$$('[id]').map((el) => '[id="' + el.getAttribute('id') + '"]');
  const action = spec.action || { selector: '[id="bump"]', type: 'click' };
  const texts = {};
  const read = () => {
    for (const sel of watch) {
      // (the texts of all the elements the selector matches, joined with |)
      (texts[sel] = texts[sel] || []).push(b.$$(sel).map((el) => el.textContent).join('|'));
    }
  };
  read();
  b.start(runtime);
  await settle(20);
  read();
  const target = b.$(action.selector);
  if (action.type === 'click') target.click();
  else target.dispatchEvent({ type: action.type, bubbles: true, cancelable: true });
  await settle(40);
  read();
  console.log(JSON.stringify({ texts, errors: errors.concat(b.errors.map(String)), fetches: b.fetches.map((f) => f.url) }));
}

main().catch((e) => {
  console.log(JSON.stringify({ fatal: (e && e.stack) || String(e) }));
  process.exit(1);
});
