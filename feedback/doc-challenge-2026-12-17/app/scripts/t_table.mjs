import { launch, newPage, sleep } from "./cdp.mjs";
const B = "http://127.0.0.1:9300";
const br = await launch(9305);
try {
  const pg = await newPage(br);
  await pg.goto(B + "/table-live");
  console.log("initial:", await pg.text("#tsum"));
  await pg.type("#tq", "kraków", 800);
  console.log("filter kraków:", await pg.text("#tsum"), "| first row:", await pg.text("tbody tr td:nth-child(3)"));
  await pg.eval(`(()=>{const s=document.querySelector('#tsort'); s.value='price'; s.dispatchEvent(new Event('change',{bubbles:true}));})()`); await sleep(800);
  console.log("sort price:", await pg.texts("tbody tr td:nth-child(5)").then(a=>a.slice(0,3)));
  await pg.click("#tdir", 800);
  console.log("desc:", await pg.texts("tbody tr td:nth-child(5)").then(a=>a.slice(0,3)));
  await pg.click("#tlast", 800); console.log("last:", await pg.text("#tsum"));
  await pg.click("#tzero", 800); console.log("page0:", await pg.text("#tsum"), "| err:", await pg.text("#terr"));
  await pg.eval(`(()=>{const s=document.querySelector('#tsort'); s.value='bogus'; s.dispatchEvent(new Event('change',{bubbles:true}));})()`); await sleep(800);
  console.log("bogus sort err:", await pg.text("#terr"));
  // rapid typing: latest wins?
  await pg.eval(`(()=>{const s=document.querySelector('#tsort'); s.value='id'; s.dispatchEvent(new Event('change',{bubbles:true}));})()`); await sleep(500);
  for (const v of ["a","al","alp","alph","alpha","alpha ","alpha z"]) await pg.type("#tq", v, 0);
  await sleep(1500);
  console.log("after rapid typing 'alpha z':", await pg.text("#tsum"), "input:", await pg.eval("document.querySelector('#tq').value"));
  for (const v of ["x","xy","k"]) await pg.type("#tq", v, 0);
  await sleep(1500);
  console.log("after rapid typing ending 'k':", await pg.text("#tsum"));
  console.log("logs:", pg.logs.filter(l=>!l.includes("favicon")));
} finally { br.close(); }
