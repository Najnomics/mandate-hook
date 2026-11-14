// Headless smoke test of the Mandate Hook console against the live Unichain Sepolia deployment.
// Injects an EIP-1193 wallet backed by KEY_FILE (never logged).
//   KEY_FILE=/home/box/.secrets/mandate.key WEB=http://127.0.0.1:3011 node e2e/testnet-smoke.mjs
import { chromium } from "playwright-core";
import { createWalletClient, createPublicClient, http, parseGwei } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { unichainSepolia } from "viem/chains";
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), "../..");
const WEB = process.env.WEB ?? "http://127.0.0.1:3011";
const RPC = process.env.NEXT_PUBLIC_RPC_1301 ?? process.env.RPC ?? "https://sepolia.unichain.org";
const KEY_FILE = process.env.KEY_FILE ?? "/home/box/.secrets/mandate.key";
const SHOTS = path.join(ROOT, "docs/testnet-smoke");
const dep = JSON.parse(fs.readFileSync(path.join(ROOT, "deployments/1301.json"), "utf8"));

const pkRaw = fs.readFileSync(KEY_FILE, "utf8").trim();
const pk = (pkRaw.startsWith("0x") ? pkRaw : `0x${pkRaw}`);
const account = privateKeyToAccount(pk);
const pc = createPublicClient({ chain: unichainSepolia, transport: http(RPC) });
const wallet = createWalletClient({ account, chain: unichainSepolia, transport: http(RPC) });

const results = [];
let flow = null;
function begin(name) { flow = { name, checks: [], ok: true }; results.push(flow); console.log(`\n=== ${name}`); }
function check(cond, msg) {
  flow.checks.push(`${cond ? "PASS" : "FAIL"} ${msg}`);
  if (!cond) flow.ok = false;
  console.log(`  ${cond ? "✓" : "✗"} ${msg}`);
}
async function eventually(fn, msg, ms = 20000) {
  const end = Date.now() + ms; let last;
  while (Date.now() < end) {
    try { last = await fn(); if (last === true) return check(true, msg); }
    catch (e) { last = e.message; }
    await new Promise((r) => setTimeout(r, 500));
  }
  check(false, `${msg} (last: ${JSON.stringify(last, (_, v) => typeof v === "bigint" ? String(v) : v)})`);
}

const browser = await chromium.launch({ executablePath: "/usr/bin/google-chrome", args: ["--no-sandbox", "--disable-dev-shm-usage"] });
const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 } });
const page = await ctx.newPage();
fs.mkdirSync(SHOTS, { recursive: true });

// Injected wallet starts on mainnet so we exercise wrong-network + switch, then signs via the funded key.
let walletChain = 1;
await page.exposeFunction("__rpc", async (method, paramsJson) => {
  const params = JSON.parse(paramsJson);
  try {
    if (method === "eth_requestAccounts" || method === "eth_accounts") {
      return JSON.stringify({ result: [account.address] });
    }
    if (method === "eth_chainId") return JSON.stringify({ result: `0x${walletChain.toString(16)}` });
    if (method === "eth_accounts") return JSON.stringify({ result: [account.address] });
    if (method === "wallet_switchEthereumChain" || method === "wallet_addEthereumChain") {
      walletChain = parseInt(params[0].chainId, 16);
      setTimeout(() => page.evaluate((c) => window.ethereum._emit("chainChanged", c), params[0].chainId).catch(() => {}), 40);
      return JSON.stringify({ result: null });
    }
    if (method === "eth_sendTransaction") {
      if (walletChain !== 1301) return JSON.stringify({ error: { code: 4901, message: "wallet on wrong chain" } });
      const tx = params[0];
      const hash = await wallet.sendTransaction({
        to: tx.to,
        data: tx.data ?? tx.input,
        value: tx.value ? BigInt(tx.value) : 0n,
        gas: tx.gas ? BigInt(tx.gas) : undefined,
        maxFeePerGas: parseGwei("0.002"),
        maxPriorityFeePerGas: 1n,
      });
      return JSON.stringify({ result: hash });
    }
    if (method === "personal_sign") {
      const sig = await wallet.signMessage({ message: { raw: params[0] } });
      return JSON.stringify({ result: sig });
    }
    if (method === "eth_signTypedData_v4") {
      const payload = typeof params[1] === "string" ? JSON.parse(params[1]) : params[1];
      const { domain, types, message, primaryType } = payload;
      const { EIP712Domain: _omit, ...rest } = types;
      const sig = await wallet.signTypedData({ domain, types: rest, primaryType, message });
      return JSON.stringify({ result: sig });
    }
    const r = await fetch(RPC, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: Date.now(), method, params }),
    }).then((x) => x.json());
    return JSON.stringify(r.error ? { error: r.error } : { result: r.result });
  } catch (e) {
    return JSON.stringify({ error: { message: e.message ?? String(e) } });
  }
});

await page.addInitScript(() => {
  const l = {};
  window.ethereum = {
    isMetaMask: true,
    on: (e, f) => (l[e] ??= []).push(f),
    removeListener: (e, f) => { l[e] = (l[e] ?? []).filter((g) => g !== f); },
    _emit: (e, v) => (l[e] ?? []).forEach((f) => f(v)),
    request: async ({ method, params }) => {
      const o = JSON.parse(await window.__rpc(method, JSON.stringify(params ?? [])));
      if (o.error) { const err = new Error(o.error.message); err.code = o.error.code; throw err; }
      return o.result;
    },
  };
});

await page.goto(WEB, { waitUntil: "networkidle", timeout: 60000 });

begin("read path — Unichain Sepolia deployment");
await page.selectOption('[data-testid="chain"]', "1301");
await eventually(() => page.locator('[data-testid="stat-strikes"]').textContent().then((t) => t && t.includes("2")), "strikes read as 2 / max");
await eventually(() => page.locator('[data-testid="stat-curator"]').textContent().then((t) => /QUARANTINED/i.test(t || "")), "curator shows QUARANTINED");
await eventually(() => page.locator('[data-testid="stat-breaker"]').textContent().then((t) => /Sentinel|Quarantine|armed|Breaker/i.test(t || "")), "breaker panel populated");
await eventually(() => page.locator('[data-testid="stat-range"]').textContent().then((t) => t && t.includes("-81000") && t.includes("-79200")), "current range is the rebalanced band");
await eventually(() => page.locator('[data-testid="contracts"]').textContent().then((t) => t && t.toLowerCase().includes(dep.hook.slice(0, 10).toLowerCase())), "footer shows hook address");
await eventually(async () => {
  const href = await page.locator('[data-testid="contracts"] a').first().getAttribute("href");
  return !!(href && href.includes(dep.hook) && href.includes("uniscan"));
}, "hook address links to Uniscan");
await eventually(() => page.locator('[data-testid="events"] li').count().then((n) => n > 0), "on-chain event feed has entries");
await eventually(() => page.locator('[data-testid="pending"]').textContent().then((t) => /Looser mandate queued/i.test(t || "")), "pending looser mandate visible");
await eventually(async () => {
  const text = (await page.locator('[data-testid="reactive"]').textContent().catch(() => "")) || "";
  return /1/.test(text); // shocks or callbacks at least 1
}, "Reactive panel shows the live shock/callback");
await page.screenshot({ path: path.join(SHOTS, "01-readonly.png"), fullPage: true });

begin("injected wallet — wrong network then switch + connect");
await page.selectOption('[data-testid="wallet"]', "Injected wallet");
await eventually(() => page.locator('[data-testid="wrong-network"]').isVisible(), "wrong-network banner appears (wallet starts on mainnet)");
await page.locator('[data-testid="wrong-network"] button').click();
await eventually(() => page.locator('[data-testid="wrong-network"]').count().then((n) => n === 0), "banner clears after switch to Unichain Sepolia");
await eventually(() => page.locator('[data-testid="whoami"]').textContent().then((t) => t && t.toLowerCase().includes(account.address.slice(0, 6).toLowerCase())), "connected as the funded test wallet");
await page.screenshot({ path: path.join(SHOTS, "02-connected.png"), fullPage: true });

begin("write path — permissionless checkpoint");
const before = await pc.getBlockNumber();
await page.locator('[data-testid="checkpoint"]').click();
await eventually(() => page.locator('[data-testid="toast"]').textContent().then((t) => t && t.includes("✓")), "checkpoint toast reports success", 60000);
await eventually(async () => {
  const logs = await pc.getContractEvents({
    address: dep.hook,
    abi: JSON.parse(fs.readFileSync(path.join(ROOT, "frontend/src/abi/MandateHook.json"), "utf8")),
    eventName: "Checkpoint",
    fromBlock: before,
    toBlock: "latest",
  });
  if (logs.length) {
    const hash = logs[logs.length - 1].transactionHash;
    fs.writeFileSync(path.join(SHOTS, "checkpoint-tx.txt"), hash);
    console.log("  checkpoint tx", hash);
    return true;
  }
  return false;
}, "Checkpoint event landed on Unichain Sepolia", 60000);
await page.screenshot({ path: path.join(SHOTS, "03-checkpoint.png"), fullPage: true });

await browser.close();

const failed = results.filter((r) => !r.ok);
console.log("\n======== SUMMARY ========");
for (const r of results) {
  console.log(`${r.ok ? "PASS" : "FAIL"} ${r.name}`);
  for (const c of r.checks) console.log("  " + c);
}
if (failed.length) {
  console.error(`\n${failed.length} flow(s) failed`);
  process.exit(1);
}
console.log("\nAll testnet smoke flows passed.");
