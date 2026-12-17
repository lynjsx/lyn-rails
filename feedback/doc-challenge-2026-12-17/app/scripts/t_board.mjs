import { launch, newPage, sleep } from "./cdp.mjs";
const B = "http://127.0.0.1:9300";
const A = await launch(9306), Bb = await launch(9307);
const items = (pg) => pg.eval(`[...document.querySelectorAll('#items li')].map(li=>li.querySelector('.txt').textContent+':'+li.querySelector('.votes').textContent).join(', ')`);
try {
  const pa = await newPage(A), pb = await newPage(Bb);
  await pa.goto(B + "/board"); await pb.goto(B + "/board");
  console.log("A initial:", await items(pa), "| B initial:", await items(pb));
  await pa.type("#btext", "<img src=x onerror=alert(1)> from A", 50); await pa.click("#badd", 400);
  console.log("A after add:", await items(pa));
  let t0 = Date.now(), seen = false;
  while (Date.now() - t0 < 15000) { if ((await items(pb)).includes("from A")) { seen = true; break; } await sleep(250); }
  console.log(`B saw A's item: ${seen} after ${Date.now() - t0} ms ->`, await items(pb));
  console.log("B img injected?", await pb.eval("document.querySelectorAll('#items img').length"));
  await pb.type("#btext", "", 50); await pb.click("#badd", 400); console.log("B empty add err:", await pb.text("#berr"));
  // concurrent votes from both sessions
  const id = await pa.eval("document.querySelector('#items li').dataset.id");
  await Promise.all([
    (async () => { for (let i = 0; i < 20; i++) await pa.click(`#items li[data-id="${id}"] .vote`, 0); })(),
    (async () => { for (let i = 0; i < 20; i++) await pb.click(`#items li[data-id="${id}"] .vote`, 0); })(),
  ]);
  await sleep(4000);
  console.log("votes A:", await items(pa), "| B:", await items(pb));
  const server = await (await fetch(B + "/_lyn/rpc", { method: "POST", headers: { "Content-Type": "application/json", "X-Lyn-Rpc": "1" }, body: JSON.stringify({ fn: "list_items", args: [] }) })).json();
  console.log("server:", JSON.stringify(server.result));
  // rapid clicks: 50 clicks, each calls a server function
  for (let i = 0; i < 50; i++) await pa.click("#rapid", 0);
  await sleep(2000);
  console.log("rapid clicks/server value:", await pa.text("#rapidv"));
  // ticker form 2: plain payload
  for (const v of [64000, { nested: "<b>x</b>" }, null, "str"]) {
    await fetch(B + "/api/ticker", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ value: v }) });
    t0 = Date.now(); let last;
    while (Date.now() - t0 < 12000) { last = await pb.text("#ticker"); if (last !== "ticker: " + (v === null ? "__" : (typeof v === "object" ? "" : v)) ) {} if (typeof v !== "object" && last === "ticker: " + v) break; await sleep(300); }
    await sleep(v && typeof v === "object" ? 6000 : 0);
    console.log(`ticker after push ${JSON.stringify(v)}: ${await pb.text("#ticker")} (${Date.now() - t0} ms)`);
  }
  console.log("A logs:", [...new Set(pa.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0]))]);
  console.log("B logs:", [...new Set(pb.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0]))]);
} finally { A.close(); Bb.close(); }
