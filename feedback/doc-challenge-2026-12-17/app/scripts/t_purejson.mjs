import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9306);
try {
  const pg = await newPage(br);
  await pg.goto("http://127.0.0.1:9300/pure/p-json-gen", 800);
  console.log("before click:", await pg.text("p[data-pe-e]"));
  await pg.click("p[data-pe-e]", 400);
  console.log("after click:", await pg.text("p[data-pe-e]"));
  console.log(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0]));
} finally { br.close(); }
