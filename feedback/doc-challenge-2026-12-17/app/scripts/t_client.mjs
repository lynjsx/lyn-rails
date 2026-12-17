import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9305);
const titles = (pg) => pg.eval(`[...document.querySelectorAll('.proj')].map(d=>d.querySelector('h3').textContent+': '+[...d.querySelectorAll('li.task')].map(li=>li.dataset.tid+'='+li.querySelector('.title').value+(li.querySelector('.chk').checked?'[x]':'[ ]')+'{'+li.querySelector('.terr').textContent+'}'+li.querySelector('.tags').textContent).join(' | '))`);
try {
  const pg = await newPage(br);
  await pg.goto("http://127.0.0.1:9300/client");
  console.log("SSR total:", await pg.text("#total"));
  console.log("SSR errors:", await pg.texts("#errors li"));
  await pg.type("#order", "Mug, 2, 18.5\nStickers, 10, 0.35\nLaptop, 1, 1299.99\nbroken line\nPen, x, 1\nFree, 1, 0", 300);
  console.log("browser total (same input):", await pg.text("#total"));
  console.log("browser errors:", await pg.texts("#errors li"));
  await pg.type("#order", "A, 3, 0.1\nB, 3, 0.2\nC, 1000000, 1234.5\n,,\nD,1,1,1\nE, 007, 1\nF, -2, 5", 300);
  console.log("browser total 2:", await pg.text("#total"), await pg.texts("#errors li"));
  console.log("initial:", await titles(pg));
  await pg.type("#draft", "ab", 200); console.log("draft err:", await pg.text("#draft-err"), "disabled:", await pg.eval("document.querySelector('#addbtn').disabled"));
  await pg.type("#draft", "Ship it #release #v2", 200); await pg.click("#addbtn", 300);
  console.log("after add:", await titles(pg), "| counts", await pg.text("#counts"));
  await pg.click('.proj[data-id="1"] li.task[data-tid="100"] .up', 300);
  await pg.click('.proj[data-id="1"] li.task[data-tid="100"] .up', 300);
  await pg.click('.proj[data-id="1"] li.task[data-tid="100"] .up', 300);
  console.log("after 3x up:", await titles(pg));
  // focus+typed text should stay with the row after reorder
  await pg.eval(`document.querySelector('li.task[data-tid="2"] .title').focus()`);
  await pg.type('li.task[data-tid="2"] .title', "Write spec", 300);
  console.log("dup title:", await titles(pg));
  await pg.click('li.task[data-tid="2"] .down', 300);
  console.log("after down (focus on):", await pg.eval("document.activeElement && document.activeElement.closest('li') && document.activeElement.closest('li').dataset.tid"), await titles(pg));
  await pg.click('li.task[data-tid="1"] .chk', 300);
  console.log("after toggle:", await titles(pg), await pg.text("#counts"));
  await pg.click("#addproj", 300);
  await pg.eval(`(()=>{const s=document.querySelector('#target'); s.value='100'; s.dispatchEvent(new Event('change',{bubbles:true}));})()`);
  console.log("target options:", await pg.texts("#target option"));
  const last = await pg.eval("document.querySelector('#target').options[document.querySelector('#target').options.length-1].value");
  await pg.eval(`(()=>{const s=document.querySelector('#target'); s.value='${last}'; s.dispatchEvent(new Event('change',{bubbles:true}));})()`);
  await pg.type("#draft", "Into new project", 100); await pg.click("#addbtn", 300);
  console.log("after add to new project:", await titles(pg));
  // rapid: add 30 tasks quickly
  for (let i = 0; i < 30; i++) { await pg.type("#draft", "Bulk task " + i, 0); await pg.click("#addbtn", 0); }
  await sleep(500);
  console.log("bulk counts:", await pg.text("#counts"));
  // delete everything in project 1
  for (let i = 0; i < 5; i++) { const ok = await pg.eval(`(()=>{const b=document.querySelector('.proj[data-id="1"] li.task .del'); if(b){b.click(); return true} return false})()`); await sleep(100); }
  console.log("after deletes:", (await titles(pg)).slice(0, 2));
  console.log("logs:", pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0]));
} finally { br.close(); }
