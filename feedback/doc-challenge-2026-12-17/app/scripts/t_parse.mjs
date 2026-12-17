import { launch, newPage, sleep } from "./cdp.mjs";
const B = "http://127.0.0.1:9300";
const br = await launch(9305);
try {
  const pg = await newPage(br);
  await pg.goto(B + "/parse");
  await pg.click("#run-csv", 600);
  console.log("csv:", await pg.text("#widths"), JSON.stringify(await pg.eval(`[...document.querySelectorAll('#csv-out tr')].map(tr=>[...tr.children].map(td=>td.textContent))`)));
  await pg.type("#csv", 'a,"b\n', 100); await pg.click("#run-csv", 600);
  console.log("csv bad:", await pg.text("#err"));
  await pg.click("#run-expr", 600); console.log("expr:", await pg.text("#value"));
  await pg.type("#expr", "1/0", 50); await pg.click("#run-expr", 600); console.log("expr err:", await pg.text("#err"));
  await pg.click("#run-md", 600); console.log("md:", await pg.html("#md-out"));
  await pg.type("#json", JSON.stringify({ a: [1, 2.5, "é👨‍👩‍👧", null, true], "10": 1, "2": 2, b: { c: -0 } }), 50); await pg.click("#run-json", 900);
  console.log("json:", await pg.text("#jout"), "err:", await pg.text("#err"));
  await pg.type("#json", "[".repeat(1000) + "]".repeat(1000), 50); await pg.click("#run-json", 1500);
  console.log("json depth 1000:", await pg.text("#jout"), "err:", await pg.text("#err"));
  console.log("logs:", pg.logs.filter(l => !l.includes("favicon")));
} finally { br.close(); }
