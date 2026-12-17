import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9306);
try {
  const pg = await newPage(br);
  for (const u of ["/about", "/about", "/deep", "/about"]) {
    await pg.goto("http://127.0.0.1:9300" + u, 2000);
    console.log(u, "aria-current:", await pg.eval(`[...document.querySelectorAll('a[aria-current]')].map(a=>a.getAttribute('href'))`), "scripts:", await pg.eval(`[...document.scripts].map(s=>s.src||('inline:'+s.type)).join(' ')`));
  }
} finally { br.close(); }
