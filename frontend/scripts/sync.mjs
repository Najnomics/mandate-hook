// Copies ABIs from forge `out/` and deployments/*.json into the frontend.
import fs from "node:fs";
import path from "node:path";
const root = path.resolve(import.meta.dirname, "../..");
for (const c of ["MandateHook", "MandateLens", "MandateSentinelReactive", "MandateSentinelCallback", "IUniswapV4Router04"]) {
  const abi = JSON.parse(fs.readFileSync(`${root}/out/${c}.sol/${c}.json`, "utf8")).abi;
  fs.writeFileSync(`${root}/frontend/src/abi/${c}.json`, JSON.stringify(abi, null, 2));
}
const out = {};
for (const f of fs.readdirSync(`${root}/deployments`)) {
  const m = f.match(/^(\d+)\.json$/);
  if (m) out[m[1]] = JSON.parse(fs.readFileSync(`${root}/deployments/${f}`, "utf8"));
}
fs.writeFileSync(`${root}/frontend/src/deployments.json`, JSON.stringify(out, null, 2));
console.log("synced chains:", Object.keys(out).join(", "));
