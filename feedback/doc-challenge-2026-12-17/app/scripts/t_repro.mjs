import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9306);
const unesc = (t) => t.replace(/<!--.*?-->/g, "").replace(/<[^>]+>/g, "").replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
try {
  const html = await (await fetch("http://127.0.0.1:9300/repro")).text();
  const pg = await newPage(br);
  await pg.goto("http://127.0.0.1:9300/repro", 800); await pg.click("#r_btn", 500);
  for (const m of html.matchAll(/<li id="(r_[a-z]+)">(.*?)<\/li>/gs)) {
    const dom = await pg.text("#" + m[1]);
    console.log(m[1].padEnd(9), "server:", JSON.stringify(unesc(m[2])).padEnd(40), "browser:", JSON.stringify(dom), unesc(m[2]) === dom ? "" : "  <-- DIFF");
  }
  console.log(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0]));
} finally { br.close(); }
