import { launch, newPage, sleep } from "./cdp.mjs";
const B = "http://127.0.0.1:9300";
const br = await launch(9305);
try {
  const pg = await newPage(br);
  await pg.goto(B + "/deep");
  console.log("deep-count before:", await pg.text(".deep-count"));
  for (let i = 0; i < 25; i++) await pg.click(".deep-inc", 0);
  await sleep(300);
  console.log("deep-count after 25 rapid clicks:", await pg.text(".deep-count"));
  console.log("tree li:", await pg.eval("document.querySelectorAll('#tree li').length"));
  console.log("logs:", pg.logs);
} finally { br.close(); }
