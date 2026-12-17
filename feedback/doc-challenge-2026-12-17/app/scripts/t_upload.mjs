import { launch, newPage, sleep } from "./cdp.mjs";
const br = await launch(9306);
try {
  const pg = await newPage(br);
  await pg.goto("http://127.0.0.1:9300/upload", 800);
  const up = async (name, type, size, head) => {
    await pg.eval(`(()=>{const dt=new DataTransfer(); const bytes=new Uint8Array(${size}); const h=${JSON.stringify(head)}; for(let i=0;i<h.length;i++) bytes[i]=h[i]; dt.items.add(new File([bytes], ${JSON.stringify(name)}, {type:${JSON.stringify(type)}})); const el=document.querySelector('#file'); el.files=dt.files; el.dispatchEvent(new Event('change',{bubbles:true}));})()`);
    await sleep(1500);
    console.log(name, size, "=>", await pg.text("#ustatus"), "| ok:", await pg.text("#uok"), "| err:", await pg.text("#uerr"), "| progress seen:", (await pg.text("#useen")).slice(0, 80));
  };
  await up("ok.png", "image/png", 100000, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  await up("fake.png", "image/png", 500, [0x3c, 0x73]);
  await up("big.png", "image/png", 300000, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  await up("huge.txt", "text/plain", 11 * 1024 * 1024, [0x41]);
  console.log("logs:", [...new Set(pg.logs.filter(l => !l.includes("favicon")).map(l => l.split("\n")[0].slice(0, 200)))]);
} finally { br.close(); }
