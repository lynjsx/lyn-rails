import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9306);
const ids = ["chain", "case", "casestr", "nested", "unless", "andnil", "next", "sel", "nest3"];
const unesc = (t) => t.replace(/<!--.*?-->/g, "").replace(/<[^>]+>/g, "").replace(/&quot;/g, '"').replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
try {
  const pg = await newPage(br);
  for (const n of ["-1000", "-5", "0", "0.5", "3", "6", "7", "50", "500", "1e16", "a", "42"]) {
    const html = await (await fetch("http://127.0.0.1:9300/cond/" + n)).text();
    const ssr = Object.fromEntries(ids.map(id => { const m = html.match(new RegExp(`<(p|ul) id="${id}"[^>]*>(.*?)</\\1>`, "s")); return [id, m ? unesc(m[2]) : null]; }));
    await pg.goto("http://127.0.0.1:9300/cond/" + n, 300);
    const dom = Object.fromEntries(await Promise.all(ids.map(async id => [id, await pg.text("#" + id)])));
    const d = ids.filter(id => ssr[id] !== dom[id]).map(id => `${id}: server=${JSON.stringify(ssr[id])} browser=${JSON.stringify(dom[id])}`);
    console.log(`n=${n}`, d.length ? "\n   " + d.join("\n   ") : "same: " + JSON.stringify(dom));
  }
  console.log("logs:", [...new Set(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0].slice(0, 200)))]);
} finally { br.close(); }
