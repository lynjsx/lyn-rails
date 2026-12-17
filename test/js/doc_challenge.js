'use strict';

// Server and browser render the same text (the doc challenge of 2026-12-17).
//   node doc_challenge.js <pages.json> <runtime/dist> <path> [spec]
// Loads the page the server rendered and prints, for each watched element, its text as the server sent it, after the
// islands hydrated, and after an action: {"texts": {selector: [server, hydrated, after]}, "errors": [...]}.
// spec (JSON, optional): {"watch": [selectors], "action": {"selector": ..., "type": "click" | "submit"}}; a selector's
// text is that of all the elements it matches, joined with |. Without a spec, every element with an id is watched and
// the action is a click on #bump (which changes the state and puts it back, so every binding is computed again).
// "actions": [...] instead of "action" runs several, reading the texts after each. An action of type "focus" focuses
// its element (with its caret at "caret", if given); "active" then reports, after each read, the focused element's
// HTML and whether it is the very element that was focused: {"active": [[html, same], ...]}, and "caret" the last
// focused element's caret and how many times the runtime set it.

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
  const actions = spec.actions || [spec.action || { selector: '[id="bump"]', type: 'click' }];
  const texts = {};
  const active = [];
  let focused = null;
  const read = () => {
    for (const sel of watch) {
      // (the texts of all the elements the selector matches, joined with |)
      (texts[sel] = texts[sel] || []).push(b.$$(sel).map((el) => el.textContent).join('|'));
    }
    const el = global.document.activeElement;
    active.push(el && el !== global.document.body ? [el.outerHTML, el === focused] : null);
  };
  read();
  b.start(runtime);
  await settle(20);
  read();
  for (const action of actions) {
    const target = b.$(action.selector);
    if (!target) throw new Error('no element for ' + action.selector);
    if (action.type === 'focus') {
      focused = target;
      if (action.caret !== undefined) {
        target.selectionStart = target.selectionEnd = action.caret;
        target.setSelectionRange = function setSelectionRange(start, end) {
          this.selectionStart = start;
          this.selectionEnd = end;
          this.caretSets = (this.caretSets || 0) + 1;
        };
      }
      target.focus();
    } else if (action.type === 'click') target.click();
    else target.dispatchEvent({ type: action.type, bubbles: true, cancelable: true });
    await settle(40);
    read();
  }
  // (the focused element's caret, and how many times the runtime put it back)
  const caret = focused && focused.selectionStart !== undefined ? [focused.selectionStart, focused.caretSets || 0] : null;
  console.log(JSON.stringify({ texts, active, caret, errors: errors.concat(b.errors.map(String)), fetches: b.fetches.map((f) => f.url) }));
}

main().catch((e) => {
  console.log(JSON.stringify({ fatal: (e && e.stack) || String(e) }));
  process.exit(1);
});
