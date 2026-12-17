import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9306);
try {
  const pg = await newPage(br);
  let t = Date.now(); await pg.goto("http://127.0.0.1:9300/client-big", 0);
  const until = async (cond) => { const t0 = Date.now(); while (!(await pg.eval(cond))) { await sleep(20); if (Date.now() - t0 > 60000) return -1; } return Date.now() - t0; };
  console.log("load+hydrate ms:", Date.now() - t, await pg.text("#ccount"));
  for (const v of ["krak", "kraków alpha", "zzz", ""]) {
    const t1 = await pg.eval(`(()=>{const el=document.querySelector('#cq'); const t=performance.now(); el.value=${JSON.stringify(v)}; el.dispatchEvent(new Event('input',{bubbles:true})); return performance.now()-t})()`);
    await sleep(100);
    console.log(`filter ${JSON.stringify(v)}: sync update ${t1.toFixed(0)} ms ->`, await pg.text("#ccount"), "rows in DOM:", await pg.eval("document.querySelectorAll('tbody tr').length"));
  }
  console.log("logs:", [...new Set(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0].slice(0, 200)))]);
} finally { br.close(); }
