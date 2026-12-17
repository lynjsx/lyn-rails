// Minimal Chrome DevTools Protocol driver (Node 22+ global WebSocket)
import { spawn } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export async function launch(port = 9305) {
  const dir = mkdtempSync(join(process.env.SCRATCH || tmpdir(), "chrome-"));
  const proc = spawn(CHROME, ["--headless=new", `--remote-debugging-port=${port}`, `--user-data-dir=${dir}`,
    "--no-first-run", "--no-default-browser-check", "--disable-gpu", "about:blank"], { stdio: "ignore" });
  let ver;
  for (let i = 0; i < 50; i++) {
    try { ver = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json(); break; } catch { await sleep(200); }
  }
  return { proc, port, close: () => proc.kill() };
}

export async function newPage(browser) {
  const t = await (await fetch(`http://127.0.0.1:${browser.port}/json/new?about:blank`, { method: "PUT" })).json();
  const ws = new WebSocket(t.webSocketDebuggerUrl);
  await new Promise((r) => ws.addEventListener("open", r, { once: true }));
  let id = 0; const pending = new Map(); const logs = []; const listeners = [];
  ws.addEventListener("message", (m) => {
    const msg = JSON.parse(m.data);
    if (msg.id && pending.has(msg.id)) { const { res, rej } = pending.get(msg.id); pending.delete(msg.id); msg.error ? rej(new Error(JSON.stringify(msg.error))) : res(msg.result); return; }
    if (msg.method === "Runtime.consoleAPICalled") logs.push(`[console.${msg.params.type}] ` + msg.params.args.map((a) => a.value ?? a.description ?? "").join(" "));
    if (msg.method === "Runtime.exceptionThrown") logs.push(`[exception] ${msg.params.exceptionDetails.exception?.description || msg.params.exceptionDetails.text}`);
    if (msg.method === "Log.entryAdded") logs.push(`[log.${msg.params.entry.level}] ${msg.params.entry.text} ${msg.params.entry.url || ""}`);
    listeners.forEach((f) => f(msg));
  });
  const send = (method, params = {}) => new Promise((res, rej) => { const i = ++id; pending.set(i, { res, rej }); ws.send(JSON.stringify({ id: i, method, params })); });
  await send("Runtime.enable"); await send("Page.enable"); await send("Log.enable"); await send("Network.enable");
  const page = {
    send, logs, listeners,
    async goto(url, wait = 800) {
      const loaded = new Promise((r) => { const f = (m) => { if (m.method === "Page.loadEventFired") { listeners.splice(listeners.indexOf(f), 1); r(); } }; listeners.push(f); });
      await send("Page.navigate", { url }); await Promise.race([loaded, sleep(15000)]); await sleep(wait);
    },
    async eval(expr) {
      const r = await send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true });
      if (r.exceptionDetails) throw new Error("eval failed: " + (r.exceptionDetails.exception?.description || r.exceptionDetails.text));
      return r.result.value;
    },
    async click(sel, wait = 300) { await page.eval(`(()=>{const el=document.querySelector(${JSON.stringify(sel)}); if(!el) throw new Error("no "+${JSON.stringify(sel)}); el.click(); return true})()`); await sleep(wait); },
    async type(sel, value, wait = 300) {
      await page.eval(`(()=>{const el=document.querySelector(${JSON.stringify(sel)}); if(!el) throw new Error("no "+${JSON.stringify(sel)}); el.value=${JSON.stringify(value)}; el.dispatchEvent(new Event("input",{bubbles:true})); return true})()`);
      await sleep(wait);
    },
    text: (sel) => page.eval(`(()=>{const el=document.querySelector(${JSON.stringify(sel)}); return el ? el.textContent : null})()`),
    texts: (sel) => page.eval(`[...document.querySelectorAll(${JSON.stringify(sel)})].map(e=>e.textContent)`),
    html: (sel) => page.eval(`(()=>{const el=document.querySelector(${JSON.stringify(sel)}); return el ? el.outerHTML : null})()`),
    close: () => ws.close(),
  };
  return page;
}
export { sleep };
