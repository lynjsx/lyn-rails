import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9306);
try {
  const pg = await newPage(br);
  await pg.send("Page.addScriptToEvaluateOnNewDocument", { source: "window.__alerts=[]; window.alert=(m)=>window.__alerts.push(String(m));" });
  await pg.goto("http://127.0.0.1:9300/navtest", 500);
  console.log("aria-current on layout links:", await pg.eval(`[...document.querySelectorAll('a[aria-current]')].map(a=>a.getAttribute('href'))`));
  await pg.eval("window.__marker = 1");
  await pg.click("#shallow", 300); await pg.click("#shallow", 300);
  console.log("after shallow:", await pg.eval("location.pathname+location.search"), "marker kept:", await pg.eval("window.__marker"), "path text:", await pg.text("#path"));
  await pg.eval("history.back()"); await sleep(500);
  console.log("after back:", await pg.eval("location.pathname+location.search"));
  await pg.click("#navjs", 300); console.log("navjs ->", await pg.eval("location.href"), "alerts", await pg.eval("window.__alerts"));
  await pg.click("#navext", 1000); console.log("navext ->", await pg.eval("location.href"));
  await pg.goto("http://127.0.0.1:9300/navtest", 500); await pg.eval("window.__marker = 2");
  await pg.click("#lnk", 1500);
  console.log("link click ->", await pg.eval("location.pathname"), "marker kept (SPA swap?):", await pg.eval("window.__marker"));
  await pg.goto("http://127.0.0.1:9300/navtest", 500); const len = await pg.eval("history.length");
  await pg.click("#redir", 1500); console.log("Page.redirect in handler ->", await pg.eval("location.pathname"), "history len before/after", len, await pg.eval("history.length"));
  console.log("logs:", [...new Set(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0].slice(0, 200)))]);
} finally { br.close(); }
