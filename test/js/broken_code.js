'use strict';

// Code that fails, and tag names that would run data as code, on pages Lyn Rails rendered.
//   node broken_code.js <scenario> <pages.json> <runtime/dist> [eval | element]
// pages.json: "/app" and "/app/three" (inside the layout ui/pages/app/layout.lynr, which has a Keeper island; the
// second page has three islands, Alpha, Beta and Gamma, each a counter button), "/app/three-v2" (that page after an
// edit: the islands' buttons say "v2"), "/tags" (an island that uses blocks). Prints "ok", or the failure with exit
// code 1. Mode "element" runs fetched scripts as a browser does, by adding a <script> (no lyn.evalScript).

const assert = require('assert');
const fs = require('fs');
const path = require('path');
const { FakeNode } = require('./fake-dom.js');
const { installBrowser, settle } = require('./fake-browser.js');

const [scenario, pagesFile, dist, mode] = process.argv.slice(2);
const pages = JSON.parse(fs.readFileSync(pagesFile, 'utf8'));
const runtime = path.join(path.resolve(dist), 'lyn.js');

function componentScript(page) {
  const m = /<script data-lyn-components>([\s\S]*?)<\/script>/.exec(page.body);
  assert.ok(m, 'the page has a component script');
  return m;
}

/**
 * The page with its component script split in three around Beta's code, as one script per component (a debug
 * build), and Beta's throwing before its lyn.guard() call.
 */
function splitScripts(page) {
  const m = componentScript(page);
  const code = m[1];
  const beta = code.indexOf('__lyn.guard("Beta"');
  const after = code.indexOf('__lyn.guard(', beta + 1);
  assert.ok(code.indexOf('__lyn.guard("Alpha"') >= 0 && beta > 0 && after > beta, 'each component registers in lyn.guard()');
  const scripts = [code.slice(0, beta), 'throw new Error("Beta broke");\n' + code.slice(beta, after), code.slice(after)]
    .map((c) => '<script data-lyn-components>' + c + '</script>').join('\n');
  return { ...page, body: page.body.replace(m[0], () => scripts) };
}

/** In "element" mode: an inline script added to the page runs, and an error it throws fires "error" on the window. */
function runAddedScripts(uncaught) {
  const insertBefore = FakeNode.prototype.insertBefore;
  FakeNode.prototype.insertBefore = function (node, ref) {
    const out = insertBefore.call(this, node, ref);
    const runs = node.nodeType === 1 && node.tagName === 'SCRIPT' && !node.hasAttribute('src') && !node.hasAttribute('type');
    if (runs && node.isConnected) {
      try {
        (0, eval)(node.textContent);
      } catch (err) {
        const event = { type: 'error', error: err, message: err.message, defaultPrevented: false, preventDefault() { this.defaultPrevented = true; } };
        global.dispatchEvent(event);
        if (!event.defaultPrevented) uncaught.push(err);
      }
    }
    return out;
  };
}

function start(url) {
  const b = installBrowser(pages, url);
  b.start(runtime);
  if (mode === 'element') {
    delete global.__lyn.evalScript;
    runAddedScripts(b.uncaught);
  }
  return b;
}

/**
 * Alpha and Gamma count clicks. Beta, whose new code never ran, stays as the server sent it when it had none (after
 * navigation), or keeps the code it had (a hot reload).
 */
async function othersWork(b, from, betaHadCode) {
  for (const name of ['alpha', 'beta', 'gamma']) b.$('button.' + name).click();
  await settle();
  assert.match(b.$('button.alpha').textContent, new RegExp(String(from + 1)), 'Alpha has its code and state');
  assert.match(b.$('button.beta').textContent, betaHadCode ? /1/ : /0/, 'Beta');
  assert.match(b.$('button.gamma').textContent, /1/, 'Gamma, after it, has its code');
}

function reported(b, where) {
  const errors = b.errors.filter((e) => e && e.where);
  assert.deepStrictEqual(errors.map((e) => [e.component, e.where, e.error && e.error.message]), [['Beta', where, 'Beta broke']], 'reported once');
  assert.deepStrictEqual(b.uncaught, [], 'and not also as uncaught');
}

const scenarios = {
  // One component script throws on the page navigated to: the others still run and their islands hydrate; the
  // layout's island keeps its state
  async navigating() {
    pages['/app/three'] = splitScripts(pages['/app/three']);
    const b = start('/app');
    b.$('button.keeper').click();
    await settle();
    await window.__lyn.navigate('/app/three');
    await settle(20);
    assert.strictEqual(location.pathname, '/app/three');
    assert.deepStrictEqual(b.fullLoads, [], 'the page is swapped in, not loaded again');
    await othersWork(b, 0);
    assert.strictEqual(b.$('button.keeper').textContent, '1', "the layout's island kept its state");
    b.$('button.keeper').click();
    await settle();
    assert.strictEqual(b.$('button.keeper').textContent, '2', 'and still works');
    reported(b, 'navigating');
  },

  // A component whose code throws while it registers, on a first load: only that one is left out, and the report
  // names it (each component's code runs in lyn.guard())
  async registering() {
    const m = componentScript(pages['/app/three']);
    const broken = m[0].replace('__lyn.register("Beta", ', () => '__lyn.register((() => { throw new Error("Beta broke"); })(), ');
    assert.notStrictEqual(broken, m[0]);
    pages['/app/three'] = { ...pages['/app/three'], body: pages['/app/three'].body.replace(m[0], () => broken) };
    const b = start('/app/three');
    await settle();
    await othersWork(b, 0);
    b.$('button.keeper').click();
    await settle();
    assert.strictEqual(b.$('button.keeper').textContent, '1', "the layout's island, after it in the script, works");
    reported(b, 'registering');
  },

  // One component script throws in a hot reload: the others still run, their islands hydrate and keep their state
  async hotReload() {
    pages['/_lyn/hmr'] = [{ code: 'a', css: 'c' }, { code: 'b', css: 'c' }]
      .map((fp) => ({ status: 200, headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(fp) }));
    const b = start('/app/three');
    await settle(20); // (its first look at the fingerprint)
    b.$('button.alpha').click();
    await settle();
    assert.strictEqual(b.$('button.alpha').textContent, '1');
    pages['/app/three'] = splitScripts(pages['/app/three-v2']);
    assert.strictEqual(await window.__lyn.hmrCheck(), 'code');
    await settle(20);
    assert.match(b.$('button.alpha').textContent, /^v2 1$/, 'the new markup, with the state kept');
    await othersWork(b, 1, true);
    reported(b, 'hot reload');
  },

  // An island whose blocks take their tag names from state (as a port's compiled code could pass them): an element
  // that would run that data as code (<script>, also in SVG) or send the page's URLs elsewhere (<base>) is never made
  async tagNames() {
    pages['/tags'] = {
      ...pages['/tags'],
      body: pages['/tags'].body.replace('</main>', () => '<div data-pe-id="pe-port" data-pe-comp="Port">'
        + '<!--pe:b:0--><p>hi</p><!--/pe:b:0--><!--pe:b:1--><b>before</b><p>hi</p><i>after</i><!--/pe:b:1-->'
        + '<!--pe:b:2--><!--/pe:b:2--><svg><!--pe:b:3--><circle></circle><!--/pe:b:3--></svg></div>'
        + '<script type="application/json" data-pe-state="pe-port">{"state":{"tag":"p","text":"hi","on":false,"svgTag":"circle"},"props":{}}</script></main>'),
    };
    const b = start('/tags');
    await settle();
    assert.ok(typeof __pe.h === 'function', "the page's code brought blocks");
    // Every element the runtime makes, by tag name
    const made = [];
    const { createElement, createElementNS } = document;
    document.createElement = (t) => { made.push(String(t).toLowerCase()); return createElement.call(document, t); };
    document.createElementNS = (ns, t) => { made.push(String(t).toLowerCase()); return createElementNS.call(document, ns, t); };

    const tpl = JSON.stringify({ tree: ['div', {}, ['SCRIPT', {}, 'window.ran = true'], ['b', {}, 0]], parts: [[[1, 0], 2, null]] });
    window.__lyn.register('Port', {
      blocks: {
        0: (s) => __pe.h(s.tag, null, s.text),
        1: (s) => __pe.frag(__pe.h('b', null, 'before'), __pe.h(s.tag, null, s.text), __pe.h('i', null, 'after')),
        2: (s) => (s.on ? __pe.t(tpl, null, [s.text]) : null),
        3: (s) => __pe.h(s.svgTag, { r: '1' }, s.text),
      },
    });
    window.__lyn.hydrateAll();
    const island = b.$('[data-pe-comp="Port"]');
    const P = island.__peState;
    const errors = () => b.errors.filter((e) => e && e.where);
    const reports = () => errors().map((e) => e.component + ': ' + e.where);
    const tags = (node = island) => node.childNodes.filter((n) => n.nodeType === 1).flatMap((el) => [el.tagName.toLowerCase(), ...tags(el)]);
    assert.ok(P, 'the island hydrated');
    assert.deepStrictEqual(tags(), ['p', 'b', 'p', 'i', 'svg', 'circle']);

    P.tag = 'script';
    P.text = 'window.ran = true';
    await settle();
    assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'a <script> from data renders nothing; what is around it stays');
    assert.deepStrictEqual(reports(), ['Port: rendering <script>'], 'reported once');
    for (const tag of ['SCRIPT', 'ScRiPt']) {
      P.tag = tag;
      P.text = 'window.ran = "' + tag + '"';
      await settle();
      assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'in any case');
    }
    assert.strictEqual(errors().length, 1, 'still reported once');
    P.tag = 'base';
    P.text = '';
    await settle();
    assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'nor a <base>');
    P.tag = '#node';
    await settle();
    P.tag = 42;
    await settle();
    assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'nor what is not a tag name');
    P.svgTag = 'script';
    await settle();
    P.svgTag = 'svg:script';
    await settle();
    assert.deepStrictEqual(tags(), ['b', 'i', 'svg'], 'nor an SVG script');
    // A template that holds one keeps its shape, with an inert <template> where the script was
    P.on = true;
    P.text = 'hole';
    await settle();
    const div = island.querySelector('div');
    assert.deepStrictEqual(div.childNodes.map((n) => n.tagName.toLowerCase()), ['template', 'b']);
    assert.strictEqual(div.querySelector('b').textContent, 'hole', "the template's values still go where they belong");
    // The island goes on working
    P.tag = 'p';
    P.text = 'back';
    P.svgTag = 'circle';
    await settle();
    assert.deepStrictEqual(tags(), ['p', 'b', 'p', 'i', 'div', 'template', 'b', 'svg', 'circle']);
    assert.strictEqual(island.querySelector('p').textContent, 'back');
    assert.ok(!made.includes('script') && !made.includes('base') && !made.includes('svg:script'), 'no such element was made: ' + made.join(','));
    assert.strictEqual(window.ran, undefined);
    assert.deepStrictEqual(reports(), [
      'Port: rendering <script>', 'Port: rendering <base>', 'Port: rendering <#node>', 'Port: rendering <42>', 'Port: rendering <svg:script>',
    ], 'each refused name once (any case)');
    assert.match(errors()[0].error.message, /could run data as code/);
    assert.match(errors()[2].error.message, /not a tag name/);
    // The page's own island still works
    b.$('button.toggle').click();
    await settle();
    assert.strictEqual(b.$('p.shown').textContent, '');
  },
};

console.error = () => {};
scenarios[scenario]().then(() => console.log('ok'), (e) => { console.log((e && e.stack) || String(e)); process.exit(1); });
