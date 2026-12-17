import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9306);
try {
  const pg = await newPage(br);
  pg.send("Page.navigate", { url: "http://127.0.0.1:9300/cond/42" });
  await sleep(4000);
  const r = await Promise.race([pg.eval("document.querySelector('#casestr') && document.querySelector('#casestr').textContent"), sleep(5000).then(() => "EVAL TIMEOUT (main thread busy)")]);
  console.log("casestr:", r);
  console.log(pg.logs.slice(0, 5));
} finally { br.close(); }
