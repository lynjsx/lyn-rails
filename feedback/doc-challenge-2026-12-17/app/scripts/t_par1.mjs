import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9305);
try {
  const pg = await newPage(br);
  await pg.goto("http://127.0.0.1:9300/parity/616263", 500);
  const q = `[...document.querySelectorAll('#cout li')].slice(0,6).map(li=>li.dataset.k+'='+li.textContent).join(' ')`;
  console.log("SSR:", await pg.eval(q), await pg.text("#tickv"));
  await pg.click("#go", 800);
  console.log("after:", await pg.eval(q), await pg.text("#tickv"));
  console.log(await pg.eval("typeof __pe !== 'undefined' && __pe.fn ? Object.keys(__pe.fn) : 'no __pe.fn'"));
  console.log(pg.logs);
} finally { br.close(); }
