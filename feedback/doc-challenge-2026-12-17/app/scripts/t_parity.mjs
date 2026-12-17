import { launch, newPage, sleep } from "./cdp.mjs";
const inputs = process.argv.slice(2).length ? process.argv.slice(2) : [
  "abc", "a.b,b$c, ,", " 42 ", "-7", "2.675", "0.5", "1e3", "0x1A", "1_000", "12abc", "",
  " padded ", "héllo wörld", "éCOLE ß straße", "👨‍👩‍👧,é,𝒳,ｚ,z", "שלום,עולם", "b,B,a,é,10,9,1",
  "0.1,0.2,0.3", "9007199254740993", "-0", "[1,2.0,{\"10\":1,\"2\":2}]", "{\"a\":1e400}", "a,b,,", "x\ty\nz\r\n", "a b c",
];
const br = await launch(9305);
const readJ = (pg) => pg.eval(`Object.fromEntries([...document.querySelectorAll("#jout li")].map(li=>[li.dataset.k, li.textContent]))`);
const read = (pg, sel) => pg.eval(`Object.fromEntries([...document.querySelectorAll(${JSON.stringify(sel + " li")})].map(li=>[li.dataset.k, li.textContent]))`);
const diffs = {};
const unesc = (t) => t.replace(/<!--.*?-->/g, "").replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
const ssrList = (html, id) => { const m = html.match(new RegExp('<ul id="' + id + '">(.*?)</ul>', "s")); const out = {}; if (!m) return out; for (const x of m[1].matchAll(/<li data-k="([^"]+)">(.*?)<\/li>/gs)) out[x[1]] = unesc(x[2]); return out; };
try {
  const pg = await newPage(br);
  let first = true;
  for (const inp of inputs) {
    const hex = Buffer.from(inp, "utf8").toString("hex") || "00".slice(0, 0);
    if (!hex) continue;
    await pg.goto("http://127.0.0.1:9300/parity/" + hex, 300);
    const html = await (await fetch("http://127.0.0.1:9300/parity/" + hex)).text();
    const ssr = { out: ssrList(html, "out"), outs: ssrList(html, "outs"), cout: ssrList(html, "cout"), jout: ssrList(html, "jout") };
    await pg.click("#go", 400);
    const tick = await pg.text("#tickv");
    const cl = { out: await read(pg, "#out"), outs: await read(pg, "#outs"), cout: await read(pg, "#cout"), jout: await readJ(pg) };
    for (const sec of first ? ["out", "outs", "cout", "jout"] : ["out", "outs"]) {
      for (const k of Object.keys(ssr[sec])) {
        if (ssr[sec][k] !== cl[sec][k]) (diffs[`${sec}.${k}`] ||= []).push({ input: inp, server: ssr[sec][k], browser: cl[sec][k] });
      }
      if (Object.keys(cl[sec]).length !== Object.keys(ssr[sec]).length) console.log("row count differs", sec, inp);
    }
    if (tick !== "1") console.log("tick did not update for", JSON.stringify(inp), tick);
    first = false;
  }
  for (const [k, v] of Object.entries(diffs)) { console.log(k); for (const d of v.slice(0, 6)) console.log("   ", JSON.stringify(d)); if (v.length > 6) console.log("    ... +" + (v.length - 6)); }
  console.log("logs:", [...new Set(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0]))]);
} finally { br.close(); }
