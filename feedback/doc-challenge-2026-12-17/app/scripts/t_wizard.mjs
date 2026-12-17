import { launch, newPage, sleep } from "./cdp.mjs";
const B = "http://127.0.0.1:9300";
const br = await launch(9306);
try {
  const pg = await newPage(br);
  await pg.goto(B + "/wizard/step2", 1200);
  console.log("step2 before step1:", await pg.text("#who"));
  await pg.click("#next", 800); console.log("step2 post w/o step1:", await pg.text("#pstatus"), await pg.text("#perr"));
  await pg.goto(B + "/wizard/step1", 1200);
  console.log("step1 loaded:", await pg.text("#loaded"));
  await pg.type("#name", "Zoë \"<script>\"", 50); await pg.type("#email", "not-an-email", 50);
  await pg.click("#next", 800); console.log("step1 bad email:", await pg.text("#pstatus"), "|", await pg.text("#perr"));
  await pg.type("#email", "zoe@example.com", 50); await pg.click("#next", 800);
  console.log("step1 ok:", await pg.text("#pstatus"), "| link:", await pg.html("#go2"));
  await pg.click("#go2", 1500);
  console.log("now at:", await pg.eval("location.pathname"), "| who:", await pg.text("#who"));
  await pg.eval(`(()=>{const s=document.querySelector('#plan'); s.value='evil'; s.dispatchEvent(new Event('change',{bubbles:true}));})()`);
  await pg.type("#seats", "9999", 50); await pg.click("#next", 800);
  console.log("step2 invalid:", await pg.text("#pstatus"), "|", await pg.text("#perr"));
  await pg.eval(`(()=>{const s=document.querySelector('#plan'); s.value='team'; s.dispatchEvent(new Event('change',{bubbles:true}));})()`);
  await pg.type("#seats", "12", 50); await pg.click("#next", 800);
  console.log("step2 ok:", await pg.text("#pstatus"));
  await pg.click("#go3", 1500);
  console.log("step3 summary:", await pg.text("#summary"));
  await pg.click("#finish", 800); console.log("finish:", await pg.text("#pstatus"));
  await pg.send("Page.reload"); await sleep(1500);
  console.log("after reload:", await pg.text("#summary"));
  // back button
  await pg.eval("history.back()"); await sleep(1500);
  console.log("after back:", await pg.eval("location.pathname"), await pg.text("#who"));
  console.log("logs:", [...new Set(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0]))]);
} finally { br.close(); }
