import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9306);
try {
  const pg = await newPage(br);
  await pg.goto("http://127.0.0.1:9300/client-big", 800);
  for (const [v, n] of [["zzz", 0], ["", 10000], ["a", 10000], ["krak", 1250], ["", 10000]]) {
    const ms = await pg.eval(`new Promise(res=>{const el=document.querySelector('#cq'); const t=performance.now(); el.value=${JSON.stringify(v)}; el.dispatchEvent(new Event('input',{bubbles:true})); const tick=()=>{ if(document.querySelectorAll('tbody tr').length===${n} && document.querySelector('#cq').value===${JSON.stringify(v)}) res(performance.now()-t); else requestAnimationFrame(tick)}; tick();})`);
    console.log(`filter ${JSON.stringify(v)} -> ${n} rows in ${ms.toFixed(0)} ms`);
  }
} finally { br.close(); }
