import { launch, newPage, sleep } from "./cdp.mjs";
import { readFileSync, writeFileSync } from "node:fs";
const F = "../ui/pages/deep.lynr";
const br = await launch(9306);
const orig = readFileSync(F, "utf8");
try {
  const pg = await newPage(br);
  await pg.goto("http://127.0.0.1:9300/deep", 1000);
  await pg.eval("window.__marker = 'kept'");
  for (let i = 0; i < 3; i++) await pg.click(".deep-inc", 50);
  console.log("before:", await pg.text("#deepest"));
  writeFileSync(F, orig.replace('<p id="deepest">bottom ', '<p id="deepest">bottom-edited '));
  await sleep(3000);
  console.log("after edit:", await pg.text("#deepest"), "| marker:", await pg.eval("window.__marker"));
  writeFileSync(F, orig.replace('<h1>Deep</h1>', '<h1>Deep</h2>'));
  await sleep(3000);
  console.log("after broken edit overlay:", await pg.eval("document.body.innerText.slice(0,300)"));
} finally { writeFileSync(F, orig); await sleep(1500); br.close(); }
