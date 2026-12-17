'use strict';

// What navigation swaps in and runs, and what HTML shown with html={...} can reach (hardening round 2).
//   node runtime_hardening.js <scenario> <pages.json> <runtime/dist>
// pages.json maps "/counter" (forms), or "/" and "/about" (navigation, noLayout), or "/shop", "/shop/item", "/about"
// and "/shop/item-new" (layouts, version), to the pages the framework rendered for the app that the calling test
// describes (test/spa_navigation_test.rb). Prints "ok", or the failure with exit code 1.

const assert = require('assert');
const fs = require('fs');
const path = require('path');
const { installBrowser, settle } = require('./fake-browser.js');

const [scenario, pagesFile, dist] = process.argv.slice(2);
const pages = JSON.parse(fs.readFileSync(pagesFile, 'utf8'));
const runtime = path.join(path.resolve(dist), 'lyn.js');

/**
 * A browser's own Element.prototype.closest and Node.prototype.parentElement, which the name of a form control
 * doesn't get in the way of.
 */
function nativeDom() {
  const up = (el) => { const p = el.parentNode; return p && p.nodeType === 1 ? p : null; };
  Object.defineProperty(global.Node.prototype, 'parentElement', { configurable: true, get() { return up(this); } });
  global.Element = class Element {
    closest(selector) {
      for (let el = this; el; el = up(el)) if (el.matches(selector)) return el;
      return null;
    }
  };
}

const scenarios = {
  // <form data-pe-id><input name="getAttribute"></form> in html={...} must not stop the islands of the page
  async forms() {
    const { $, $$, errors, start, document } = installBrowser(pages, '/counter');
    const forms = $$('form');
    assert.strictEqual(forms.length, 2, 'the page shows the HTML it was given');
    for (const form of forms) for (const input of form.querySelectorAll('input')) form[input.getAttribute('name')] = input;
    // Before the island in document order, as a comment shown above it
    const holder = document.createElement('div');
    holder.setAttribute('data-pe-html', '');
    document.body.insertBefore(holder, document.body.childNodes[0]);
    holder.appendChild(forms[0]);
    nativeDom();
    start(runtime);
    $('button').click();
    await settle();
    assert.strictEqual($('button').textContent, '1', 'the island around it hydrated');
    assert.strictEqual(errors.length, 0);
  },

  // Navigation swaps in pages only: not a download, not a sandboxed document, and when the new page's policy has
  // nonces, only its scripts with one run
  async navigation() {
    const pwn = 'global.pwned = (global.pwned || 0) + 1;';
    for (const page of Object.values(pages)) {
      page.headers = Object.fromEntries(Object.entries(page.headers).filter(([k]) => k.toLowerCase() !== 'content-security-policy'));
    }
    // An uploaded file that copies a page of the site, with a script of its own
    const upload = (headers, edit = (body) => body) => ({
      status: 200,
      headers: { ...pages['/about'].headers, ...headers },
      body: edit(pages['/about'].body.replace('</body>', `<script data-lyn-components>${pwn}</script></body>`)),
    });
    pages['/upload'] = upload({ 'Content-Disposition': 'attachment; filename="cv.html"' });
    pages['/sandboxed'] = upload({ 'Content-Security-Policy': "default-src 'none'; sandbox" });
    // A page whose content carries an injected script its own policy blocks: no nonce, or a guessed one
    pages['/injected'] = upload({ 'Content-Security-Policy': "script-src 'self' 'nonce-r4nd0m'" }, (body) => body
      .replace('</head>', `<script>${pwn}</script><script src="/plain.js"></script></head>`)
      .replace('</body>', `<script data-lyn-components nonce="guess">${pwn}</script>`
        + '<script data-lyn-components nonce="r4nd0m">global.allowed = true;</script></body>'));
    pages['/'].body = pages['/'].body.replace(/<script ([^>]*)data-lyn-runtime>/, '<script $1data-lyn-runtime nonce="here">');
    assert.ok(pages['/'].body.includes('nonce="here"'), "this page's runtime has a nonce");

    const b = installBrowser(pages, '/');
    b.start(runtime);
    for (const to of ['/upload', '/sandboxed']) {
      await window.__lyn.navigate(to);
      await settle();
      assert.strictEqual(global.pwned, undefined, to + ' runs no script');
      assert.deepStrictEqual(b.fullLoads, ['https://app.test' + to], to + ' is left to the browser');
      assert.strictEqual(location.pathname, '/');
      b.fullLoads.length = 0;
    }
    await window.__lyn.navigate('/injected');
    await settle();
    assert.strictEqual(location.pathname, '/injected', 'the page itself is shown');
    assert.strictEqual(global.pwned, undefined, "a script without the nonce of the page's policy does not run");
    assert.strictEqual(global.allowed, true, 'one with it does');
    const added = b.$$('script[src="/plain.js"]')[0];
    assert.ok(added && added.getAttribute('nonce') === null, "a script file without a nonce does not get this page's");
    assert.ok(!b.$$('script').some((s) => s.parentNode === document.head && /pwned/.test(s.textContent)), 'nor is an inline one added to the head');
    await window.__lyn.navigate('/about');
    await settle();
    assert.strictEqual(location.pathname, '/about');
    assert.strictEqual(b.fullLoads.length, 0, 'pages without such a policy are swapped in as before');
  },

  // Between two pages of one layout, only what is inside the layout's slot is swapped in: the layout's island keeps
  // its element and state. To a page outside it, the whole body's slot is
  async layouts() {
    const b = installBrowser(pages, '/shop');
    b.start(runtime);
    const cart = b.$('button.cart');
    cart.click();
    await settle();
    await window.__lyn.navigate('/shop/item');
    await settle(20);
    assert.strictEqual(location.pathname, '/shop/item');
    assert.deepStrictEqual(b.fullLoads, [], 'swapped in place, not loaded again');
    assert.strictEqual(b.$('button.cart'), cart, "the layout's island is the same element");
    assert.strictEqual(cart.textContent, '1', 'with its state');
    assert.strictEqual(b.$('h1').textContent, 'Item', 'the new page is shown');
    b.$('button.counter').click();
    cart.click();
    await settle();
    assert.strictEqual(b.$('button.counter').textContent, '1', "the new page's island works");
    assert.strictEqual(cart.textContent, '2', "and the layout's");
    b.$('button.adder').click();
    await settle();

    await window.__lyn.navigate('/about');
    await settle(20);
    assert.strictEqual(location.pathname, '/about');
    assert.deepStrictEqual(b.fullLoads, [], 'a page outside the layout is swapped in too, as the whole body');
    assert.strictEqual(b.$('button.cart'), null, 'the layout is gone');
    assert.strictEqual(b.$('meta[name="lyn-layouts"]').getAttribute('content'), '');
    b.$('button.counter').click();
    await settle();
    assert.strictEqual(b.$('button.counter').textContent, '1', "the page's island works");
    assert.strictEqual(b.$('p.total').textContent, '1', 'a context() value lives as long as the document');
    assert.strictEqual(b.errors.length, 0, b.errors.map(String).join());
  },

  // Pages without a layout: the body's slot is swapped
  async noLayout() {
    const b = installBrowser(pages, '/');
    b.start(runtime);
    await window.__lyn.navigate('/about');
    await settle(20);
    assert.strictEqual(location.pathname, '/about');
    assert.deepStrictEqual(b.fullLoads, [], 'swapped in place, not loaded again');
    assert.strictEqual(b.$('h1').textContent, 'About');
    assert.strictEqual(b.$$('lyn-slot').length, 1);
    b.$('button.counter').click();
    await settle();
    assert.strictEqual(b.$('button.counter').textContent, '1', "the page's island works");
    assert.strictEqual(b.errors.length, 0, b.errors.map(String).join());
  },

  // A page with another runtime (a deploy in between) is loaded in full, so its scripts run
  async version() {
    pages['/shop/item'] = pages['/shop/item-new'];
    const b = installBrowser(pages, '/shop');
    b.start(runtime);
    await window.__lyn.navigate('/shop/item');
    await settle(20);
    assert.deepStrictEqual(b.fullLoads, ['https://app.test/shop/item']);
  },
};

console.error = () => {};
scenarios[scenario]().then(() => console.log('ok'), (e) => { console.log((e && e.stack) || String(e)); process.exit(1); });
