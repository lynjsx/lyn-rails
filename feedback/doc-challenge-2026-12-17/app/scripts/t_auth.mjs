import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9306);
try {
  const pg = await newPage(br);
  await pg.goto("http://127.0.0.1:9300/secret", 1000);
  console.log("redirected to:", await pg.eval("location.pathname + location.search"));
  await pg.eval(`document.querySelector('input[name=email]').value='bob@example.com'; document.querySelector('input[name=password]').value='member-password-1'; document.querySelector('form').submit()`);
  await sleep(2500);
  console.log("after login:", await pg.eval("location.pathname"), "| me:", await pg.text("#me"));
  await pg.click("#load", 800); console.log("auth rpc:", await pg.text("#data"), await pg.text("#serr"));
  console.log("cookie visible to JS:", await pg.eval("document.cookie"));
  console.log("lyn-permissions meta:", await pg.eval("(document.querySelector('meta[name=lyn-permissions]')||{}).content"));
  await pg.goto("http://127.0.0.1:9300/admin-only", 800); console.log("admin-only as member:", await pg.eval("document.body.innerText.slice(0,60)"));
  console.log("logs:", [...new Set(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0].slice(0, 200)))]);
} finally { br.close(); }
