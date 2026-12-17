import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9305);
try {
  const pg = await newPage(br);
  await pg.goto("http://127.0.0.1:9300/ewi");
  await pg.click("#add", 500);
  for (const id of ["documented", "chained", "mapwi"]) console.log(id, "after add:", JSON.stringify(await pg.text("#" + id)));
  console.log(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0]));
} finally { br.close(); }
