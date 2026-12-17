import { launch, newPage, sleep } from "./cdp.mjs";
const B = "http://127.0.0.1:9300";
const br = await launch(9306);
try {
  const pg = await newPage(br);
  await pg.send("Page.addScriptToEvaluateOnNewDocument", { source: "window.__alerts=[]; window.alert=(m)=>window.__alerts.push(String(m));" });
  await pg.goto(B + "/hostile/" + Buffer.from("start").toString("hex"), 800);
  const payloads = ["<img src=x onerror=alert(1)>", "\"><svg onload=alert(2)>", "javascript:alert(3)", " javascript:alert(4)", "java\tscript:alert(5)", "JAVASCRIPT:alert(6)", "data:text/html,<script>alert(7)</script>", "data:image/png;base64,iVBOR", "vbscript:msgbox(8)", "a\u0000b\u0001c\u001fd", "</script><script>alert(9)</script>"];
  for (const p of payloads) {
    await pg.type("#inp", p, 100);
    await pg.click("#seturl", 100);
    await pg.click("#echo", 400);
    const r = await pg.eval(`({txt: document.querySelector('#txt').textContent, title: document.title, href: document.querySelector('#href').getAttribute('href'), src: document.querySelector('#src').getAttribute('src'), echoed: document.querySelector('#echoed').textContent, attrTitle: document.querySelector('#attrs').getAttribute('title'), imgs: document.querySelectorAll('section img').length, svgs: document.querySelectorAll('svg').length})`);
    console.log(JSON.stringify(p), "=>", JSON.stringify({ ...r, sameTxt: r.txt === p, sameEcho: r.echoed === p }));
  }
  // 1 MB string through state + RPC
  const big = "x".repeat(1024 * 1024 - 64) + "<b>end</b>";
  let t = Date.now();
  await pg.eval(`(()=>{const el=document.querySelector('#inp'); el.value=${JSON.stringify(big)}; el.dispatchEvent(new Event('input',{bubbles:true}));})()`);
  console.log("1MB input render ms:", Date.now() - t, "txt length:", await pg.eval("document.querySelector('#txt').textContent.length"));
  t = Date.now(); await pg.click("#echo", 3000);
  console.log("1MB echo:", await pg.eval("document.querySelector('#echoed').textContent.length"), "ms", Date.now() - t);
  const big2 = "y".repeat(1100000);
  await pg.eval(`(()=>{const el=document.querySelector('#inp'); el.value=${JSON.stringify(big2)}; el.dispatchEvent(new Event('input',{bubbles:true}));})()`);
  await pg.click("#echo", 2500);
  console.log("1.1MB echo result length:", await pg.eval("document.querySelector('#echoed').textContent.length"));
  console.log("alerts fired:", await pg.eval("window.__alerts"));
  console.log("logs:", [...new Set(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0].slice(0, 200)))]);
} finally { br.close(); }
