// 200 RPC calls: sequential then concurrent
const B = "http://127.0.0.1:9300";
const call = (fn, args) => fetch(B + "/_lyn/rpc", { method: "POST", headers: { "Content-Type": "application/json", "X-Lyn-Rpc": "1" }, body: JSON.stringify({ fn, args }) }).then(async r => [r.status, await r.json()]);
const N = Number(process.argv[2] || 200);
let t = performance.now();
for (let i = 0; i < N; i++) await call("bump_counter", []);
console.log(`sequential ${N}: ${(performance.now() - t).toFixed(0)} ms`);
t = performance.now();
const res = await Promise.all(Array.from({ length: N }, () => call("bump_counter", [])));
const vals = res.map(r => r[1].result).sort((a, b) => a - b);
const statuses = {}; res.forEach(r => statuses[r[0]] = (statuses[r[0]] || 0) + 1);
console.log(`concurrent ${N}: ${(performance.now() - t).toFixed(0)} ms, statuses ${JSON.stringify(statuses)}, unique results ${new Set(vals).size}, min ${vals[0]} max ${vals[vals.length - 1]}`);
t = performance.now();
const res2 = await Promise.all(Array.from({ length: N }, (_, i) => call("fetch_rows", ["a", "price", i % 2 ? "asc" : "desc", (i % 20) + 1])));
console.log(`concurrent ${N} fetch_rows (10k filter+sort each): ${(performance.now() - t).toFixed(0)} ms, ok=${res2.filter(r => r[0] === 200).length}`);
