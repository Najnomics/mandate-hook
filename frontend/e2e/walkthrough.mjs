// Judge walkthrough: drives the real Mandate Hook console (http://127.0.0.1:3011) in headless Chrome with an
// injected EIP-1193 wallet backed by anvil's unlocked accounts, and checks the chain after every UI action.
//   node e2e/walkthrough.mjs                 → assertions + screenshots in docs/judge-walkthrough/
//   VIDEO=1 NARRATION=../docs/demo/build/segments.json node e2e/walkthrough.mjs → paced recording for the demo video
import { chromium } from "playwright-core";
import { createPublicClient, http, getAddress } from "viem";
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), "../..");
const RPC = process.env.RPC ?? "http://127.0.0.1:8645";
const WEB = process.env.WEB ?? "http://127.0.0.1:3011";
const VIDEO = process.env.VIDEO === "1";
const SHOTS = path.join(ROOT, VIDEO ? "docs/demo/build/shots" : "docs/judge-walkthrough");
const dep = JSON.parse(fs.readFileSync(path.join(ROOT, "deployments/31337.json"), "utf8"));
const abi = (n) => JSON.parse(fs.readFileSync(path.join(ROOT, `frontend/src/abi/${n}.json`), "utf8"));
const hookAbi = abi("MandateHook"), lensAbi = abi("MandateLens"), rscAbi = abi("MandateSentinelReactive"), cbAbi = abi("MandateSentinelCallback");
const pc = createPublicClient({ transport: http(RPC) });

const OWNER = "Owner / LP (anvil #0)", CURATOR = "Curator (anvil #1)", ATTACKER = "Random attacker / new LP (anvil #2)", FRESH = "Fresh LP, no tokens (anvil #4)", INJ = "Injected wallet";
const CURATOR_ADDR = "0x70997970C51812dc3A010C7d01b50e0d17dc79C8";
const LP = getAddress("0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc"); // anvil #5, unlocked: the "MetaMask" user

// ------------------------------------------------------------------------------------------- reporting
const results = []; let flow = null; let t0 = Date.now(); const marks = [];
const segs = process.env.NARRATION ? JSON.parse(fs.readFileSync(process.env.NARRATION, "utf8")) : null;
let segStart = 0, segMin = 0;
function begin(name) { flow = { name, checks: [], ok: true }; results.push(flow); console.log(`\n=== ${name}`); }
function check(cond, msg) { flow.checks.push(`${cond ? "PASS" : "FAIL"} ${msg}`); if (!cond) flow.ok = false; console.log(`  ${cond ? "✓" : "✗"} ${msg}`); }
async function eventually(fn, msg, ms = 15000) {
  const end = Date.now() + ms; let last;
  while (Date.now() < end) { try { last = await fn(); if (last === true) return check(true, msg); } catch (e) { last = e.message; } await sleep(400); }
  check(false, `${msg} (last: ${JSON.stringify(last, (k, v) => (typeof v === "bigint" ? String(v) : v))})`);
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const pace = (ms) => (VIDEO ? sleep(ms) : Promise.resolve());

// ------------------------------------------------------------------------------------------- browser + wallet
const browser = await chromium.launch({ executablePath: "/usr/bin/google-chrome", args: ["--no-sandbox"] });
const ctx = await browser.newContext({ viewport: { width: 1280, height: 720 }, deviceScaleFactor: 1, ...(VIDEO ? { recordVideo: { dir: path.join(ROOT, "docs/demo/build/raw"), size: { width: 1280, height: 720 } } } : {}) });
const page = await ctx.newPage();
t0 = Date.now(); // video timeline starts with the page
fs.mkdirSync(SHOTS, { recursive: true });
let walletChain = 1; // injected wallet starts on Ethereum mainnet → wrong network
let rpcId = 0;
await page.exposeFunction("__wallet", async (method, params) => {
  const p = JSON.parse(params);
  if (method === "eth_requestAccounts" || method === "eth_accounts") return JSON.stringify({ result: [LP] });
  if (method === "eth_chainId") return JSON.stringify({ result: `0x${walletChain.toString(16)}` });
  if (method === "wallet_switchEthereumChain") {
    walletChain = parseInt(p[0].chainId, 16);
    setTimeout(() => page.evaluate((c) => window.ethereum._emit("chainChanged", c), p[0].chainId).catch(() => {}), 50);
    return JSON.stringify({ result: null });
  }
  if (walletChain !== 31337 && method === "eth_sendTransaction") return JSON.stringify({ error: { code: 4901, message: "wallet on wrong chain" } });
  const r = await fetch(RPC, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++rpcId, method, params: p }) }).then((x) => x.json());
  return JSON.stringify(r.error ? { error: r.error } : { result: r.result });
});
await page.addInitScript(() => {
  const l = {};
  window.ethereum = {
    isMetaMask: true,
    on: (e, f) => (l[e] ??= []).push(f),
    removeListener: (e, f) => (l[e] = (l[e] ?? []).filter((g) => g !== f)),
    _emit: (e, v) => (l[e] ?? []).forEach((f) => f(v)),
    request: async ({ method, params }) => {
      const o = JSON.parse(await window.__wallet(method, JSON.stringify(params ?? [])));
      if (o.error) { const e = new Error(o.error.message); e.code = o.error.code; e.data = o.error.data; throw e; }
      return o.result;
    },
  };
});
page.on("pageerror", (e) => console.log("  [pageerror]", e.message));
page.on("crash", () => console.log("  [page crashed]"));
page.on("close", () => console.log("  [page closed]"));
browser.on("disconnected", () => console.log("  [browser disconnected]"));

// ------------------------------------------------------------------------------------------- UI helpers
const tid = (id) => page.getByTestId(id);
const text = async (id) => (await tid(id).innerText()).trim();
const stat = async (id) => (await tid(`stat-${id}`).locator(".v").innerText()).trim();
const topLog = async () => (await tid("log").locator("li").first().innerText().catch(() => "")).trim();
const logCount = async () => Number(await tid("log").getAttribute("data-total"));
let shotN = 0;
async function shot(name) { const f = path.join(SHOTS, `${String(++shotN).padStart(2, "0")}-${name}.png`); await page.screenshot({ path: f, fullPage: !VIDEO }); flow.shots = [...(flow.shots ?? []), path.relative(ROOT, f)]; }
async function focus(id) { await tid(id).scrollIntoViewIfNeeded(); await pace(500); }
async function useWallet(label) { await tid("wallet").selectOption(label); await eventually(async () => (await text("whoami")).includes("·") && (await tid("wallet").inputValue()) === label, `wallet → ${label}`); await sleep(2200); await pace(600); }
async function fill(id, v) { await tid(id).fill(v); await pace(250); }
async function tt(id) { await focus(id); await tid(id).click(); await sleep(2500); }
/** Click an action and wait for its final ✓/✗ log line; returns that line. */
async function act(id, { expect = "✓", ms = 30000 } = {}) {
  await focus(id);
  const before = await logCount();
  await tid(id).click();
  const end = Date.now() + ms; let line = "";
  while (Date.now() < end) {
    const n = await logCount();
    if (n > before) { const lis = await tid("log").locator("li").allInnerTexts(); line = lis.slice(0, Math.min(n - before, lis.length)).find((x) => /[✓✗]|ignored/.test(x)) ?? ""; if (line && !(await tid("busy").count())) break; }
    await sleep(250);
  }
  await sleep(2300); // one poll interval so the UI has refreshed after the receipt
  check(line.includes(expect), `${id}: ${line.replace(/^\S+\s+/, "") || "(no result)"}`);
  await pace(900);
  return line;
}
const ui = { range: () => stat("range"), strikes: () => stat("strikes"), breaker: () => stat("breaker"), curator: () => stat("curator") };
const chain = {
  state: () => pc.readContract({ address: dep.lens, abi: lensAbi, functionName: "getVaultState", args: [dep.hook] }),
  mandate: () => pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "mandate" }),
  shares: (a) => pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "balanceOf", args: [a] }),
  events: async (name, from) => (await pc.getContractEvents({ address: dep.hook, abi: hookAbi, eventName: name, fromBlock: from })).length,
  lastViolation: async () => Number((await pc.getContractEvents({ address: dep.hook, abi: hookAbi, eventName: "MandateViolation", fromBlock: 0n })).at(-1)?.args.reason ?? -1),
};
const fmt2 = (x) => (Number(x) / 1e18).toLocaleString("en-US", { maximumFractionDigits: 2 });
async function assertVault(msg = "UI matches chain") {
  await eventually(async () => {
    const s = await chain.state(); const m = await chain.mandate();
    const want = { range: `[${s.tickLower}, ${s.tickUpper}]`, strikes: `${s.strikes} / ${m.maxStrikes}`, curator: s.curator === "0x0000000000000000000000000000000000000000" ? "revoked (passive)" : s.quarantined ? "QUARANTINED" : "active" };
    const got = { range: await ui.range(), strikes: await ui.strikes(), curator: await ui.curator() };
    return JSON.stringify(want) === JSON.stringify(got) ? true : { want, got };
  }, `${msg} (UI == chain)`);
}

// ------------------------------------------------------------------------------------------- video segments
async function card(title, lines, extra = "") {
  await page.setContent(`<html><body style="margin:0;background:#0b0e14;color:#e8ecf3;font-family:Inter,Segoe UI,Arial,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh">
    <div style="max-width:1160px;padding:40px"><div style="color:#ff4fa3;font-size:20px;letter-spacing:2px">MANDATE HOOK · UNISWAP v4 · UHI11</div>
    <h1 style="font-size:50px;margin:14px 0 22px">${title}</h1>${lines.map((l) => `<p style="font-size:26px;line-height:1.45;margin:8px 0;color:#c4cbd8">${l}</p>`).join("")}${extra}</div></body></html>`);
}
async function segment(id, setup) {
  if (!VIDEO) return;
  if (segMin) { const left = segMin - (Date.now() - segStart); if (left > 0) await sleep(left); }
  if (setup) await setup();
  segStart = Date.now(); marks.push({ id, at: (segStart - t0) / 1000 });
  segMin = (segs?.find((s) => s.id === id)?.duration ?? 0) * 1000 + 600;
}
async function openApp() { await page.goto(WEB, { waitUntil: "networkidle" }); await tid("stat-range").waitFor({ timeout: 30000 }); await pace(800); }

const box = (t, sub, c) => `<div style="border:2px solid ${c};border-radius:12px;padding:10px 14px;background:#121722"><div style="font-size:21px;font-weight:700;color:${c}">${t}</div><div style="font-size:16px;color:#aab3c5;margin-top:4px">${sub}</div></div>`;
const arrow = (t) => `<div style="color:#8b93a7;font-size:15px;text-align:center">${t}<div style="font-size:26px;line-height:1">⟶</div></div>`;
const DIAGRAM = `<div style="display:grid;grid-template-columns:300px 190px 1fr;gap:14px 10px;align-items:center;margin-top:8px">
  ${box("Curator key", "signs an EIP-712 rebalance intent; any keeper relays it", "#ff4fa3")}${arrow("executeIntent")}
  <div style="grid-row:span 4;border:2px solid #4fd1a5;border-radius:14px;padding:16px 20px;background:#0f1a17">
    <div style="font-size:24px;font-weight:800;color:#4fd1a5">MandateHook: the v4 hook IS the vault</div>
    <ul style="font-size:18px;line-height:1.6;color:#d5dbe6;padding-left:20px;margin:10px 0 0">
      <li>signature ✓ → mandate check → rebalance</li><li>off-mandate → strike → quarantine</li>
      <li>band · width · turnover budgets per epoch</li><li>EMA oracle · NAV drawdown breaker</li><li>withdraw is never blocked</li></ul></div>
  ${box("LPs", "deposit / withdraw ERC-20 vault shares", "#6aa8ff")}${arrow("deposit · withdraw")}
  ${box("Owner (governance)", "tighten instantly · loosen after the exit window", "#f5c451")}${arrow("propose · execute")}
  ${box("Reactive Network RSC", "watches PoolManager Swap logs for price shocks", "#b98cff")}${arrow("callback → sentinelTrip")}
</div>`;

// =========================================================================================== FLOWS
try {
  if (VIDEO) {
    await segment("intro", () => card("A vault manager who cannot go rogue", ["Managed liquidity vaults ask LPs to trust a curator key with everything.", "One stolen or careless key can park the whole vault at a bad price.", "Mandate Hook turns the investment policy into code the key cannot break."]));
    await segment("architecture", () => card("How it works", [], DIAGRAM));
  }

  // --------------------------------------------------------------- 1. landing + wrong network
  begin("1. Landing page (read-only) and wrong-network guard");
  await segment("landing", openApp);
  if (!VIDEO) await openApp();
  await assertVault("read-only dashboard");
  await shot("landing-readonly");
  await useWallet(INJ);
  await eventually(async () => (await tid("wrong-network").count()) === 1, "wallet on chain 1 → wrong-network banner shown");
  check(await tid("deposit").isDisabled(), "actions disabled on wrong network");
  await shot("wrong-network");
  await pace(1500);
  await page.getByRole("button", { name: "Switch network" }).click();
  await eventually(async () => (await tid("wrong-network").count()) === 0, "Switch network → banner gone (wallet_switchEthereumChain)");
  check((await text("whoami")).startsWith(LP.slice(0, 6)), `injected account ${LP.slice(0, 6)}… connected`);

  // --------------------------------------------------------------- 2. LP deposit / withdraw + edge cases
  begin("2. LP deposit / withdraw with input validation, double submit and refresh");
  await segment("lp");
  await fill("dep-weth", "1"); await fill("dep-usdc", "3000");
  await act("deposit", { expect: "insufficient balance" });
  for (const [v, err] of [["abc", "not a valid number"], ["-1", "not a valid number"], ["0", "greater than 0"], ["", "enter an amount"], ["1.0000000000000000001", "not a valid number"]]) {
    await fill("dep-weth", v); await tid("deposit").click(); await sleep(300);
    check((await topLog()).includes(err), `bad input "${v}" → ${err}`);
  }
  await shot("bad-input");
  await act("mint");
  await fill("dep-weth", "1"); await fill("dep-usdc", "3000");
  await act("deposit", { expect: "not approved" });
  await act("approve");
  const blk = await pc.getBlockNumber();
  const sh0 = await chain.shares(LP);
  await focus("deposit");
  await tid("deposit").evaluate((b) => { b.click(); b.click(); }); // double submit in the same tick
  await eventually(async () => (await tid("busy").count()) === 0 && (await chain.shares(LP)) > sh0, "deposit confirmed");
  await sleep(2500);
  check((await chain.events("Deposited", blk + 1n)) === 1, "double-click produced exactly ONE Deposited event");
  check((await topLog()).includes("✓") && (await tid("log").innerText()).includes("ignored, another action is in flight"), "second click logged as ignored");
  const sh1 = await chain.shares(LP);
  await eventually(async () => (await text("balances")).includes(`Your shares: ${fmt2(sh1)}`), `UI shares = on-chain ${fmt2(sh1)}`);
  await shot("deposit-done");
  await page.reload({ waitUntil: "networkidle" }); await tid("stat-range").waitFor();
  await eventually(async () => (await text("whoami")).startsWith(LP.slice(0, 6)) && (await text("balances")).includes(`Your shares: ${fmt2(sh1)}`), "after page refresh: same wallet + same shares (persisted)");
  await fill("wd-pct", "150"); await tid("withdraw").click(); await sleep(300);
  check((await topLog()).includes("(0, 100]"), "withdraw 150% rejected client-side");
  await fill("wd-pct", "50"); await act("withdraw");
  const sh2 = await chain.shares(LP);
  check(sh2 > 0n && sh2 * 2n <= sh1 + 1n && sh2 * 2n >= sh1 - 1n, `on-chain shares halved (${fmt2(sh1)} → ${fmt2(sh2)})`);
  await eventually(async () => (await text("balances")).includes(`Your shares: ${fmt2(sh2)}`), "UI shares updated");
  await shot("withdraw-half");
  await useWallet(FRESH);
  await fill("swap-amt", "1"); await act("swap", { expect: "insufficient mWETH balance" });
  await fill("wd-pct", "100"); await act("withdraw", { expect: "no vault shares" });

  // --------------------------------------------------------------- 3. curator signed rebalance
  begin("3. Curator signed rebalance (keeper relays)");
  await segment("rebalance");
  await useWallet(CURATOR);
  await focus("lo"); await page.getByRole("button", { name: "Centre on spot" }).click(); await pace(600);
  const lo = Number(await tid("lo").inputValue()), hi = Number(await tid("hi").inputValue());
  await eventually(async () => (await text("preflight")).includes("None"), "pre-flight says inside the mandate");
  await act("sign-relay");
  await assertVault(`range now [${lo}, ${hi}]`);
  check((await chain.state()).tickLower === lo, "on-chain tickLower = signed tickLower");
  await shot("rebalance-ok");

  // --------------------------------------------------------------- 4. violations, forged signature, quarantine
  begin("4. Stolen key: violations → strikes → quarantine; forged signature; key rotation");
  await segment("violations");
  await useWallet(ATTACKER); // relays intents signed with the real curator key
  await act("rt-outofband", { expect: "OutOfBand → strike" }); await assertVault("strike 1 (OutOfBand)");
  check((await chain.state()).strikes === 1 && (await chain.lastViolation()) === 2, "chain: strikes = 1, reason OutOfBand");
  await act("rt-narrow", { expect: "BadWidth → strike recorded → curator QUARANTINED" }); await assertVault("strike 2 (BadWidth) → QUARANTINED");
  check((await chain.state()).quarantined === true && (await chain.lastViolation()) === 3, "chain: quarantined, reason BadWidth");
  await shot("quarantined");
  const s = await chain.state();
  await act("rt-forged", { expect: "InvalidSignature" });
  const s2 = await chain.state();
  check(s2.strikes === s.strikes && s2.nonce === s.nonce, "forged signature reverted: no strike, nonce unchanged");
  await act("sign-relay", { expect: "CuratorIsQuarantined" });
  await shot("forged-rejected");

  await segment("rotate");
  await useWallet(OWNER);
  await fill("new-curator", "not-an-address"); await tid("propose-curator").click(); await sleep(300);
  check((await topLog()).includes("not a valid address"), "invalid curator address rejected");
  await fill("new-curator", CURATOR_ADDR); await act("propose-curator");
  await eventually(async () => (await tid("pending-curator").count()) === 1 && (await tid("accept-curator").isDisabled()), "accept disabled until the exit window passes");
  await shot("curator-timelock");
  await tt("tt-1h");
  await act("accept-curator"); await assertVault("key re-accepted: strikes 0, active");
  await useWallet(ATTACKER);
  await act("rt-wide", { expect: "BadWidth → strike" }); check((await chain.lastViolation()) === 3, "whole band → BadWidth");
  await act("rt-misaligned", { expect: "BadRange → strike recorded → curator QUARANTINED" }); check((await chain.lastViolation()) === 1, "misaligned ticks → BadRange");
  await assertVault("quarantined again");
  await useWallet(OWNER); await act("propose-curator"); await tt("tt-1h"); await act("accept-curator");

  // --------------------------------------------------------------- 5. governance
  begin("5. Governance: tighten instantly, loosen behind the exit window; turnover budgets");
  await segment("governance");
  await useWallet(CURATOR);
  await page.getByRole("button", { name: "Centre on spot" }).click(); await act("sign-relay");
  await useWallet(ATTACKER); await act("rt-jump", { expect: "TurnoverShift → strike" });
  check((await chain.lastViolation()) === 5, "centre jump beyond the shift budget → TurnoverShift");
  await useWallet(OWNER);
  const m0 = await chain.mandate();
  await act("tighten");
  check((await chain.mandate()).maxRebalancesPerEpoch === m0.maxRebalancesPerEpoch - 1, `tighten applied instantly (rebalances/epoch ${m0.maxRebalancesPerEpoch} → ${m0.maxRebalancesPerEpoch - 1})`);
  await eventually(async () => (await stat("epoch")).includes(`/${m0.maxRebalancesPerEpoch - 1} moves`), "UI shows the tighter budget");
  await useWallet(CURATOR);
  const st1 = await chain.state();
  await fill("lo", String(st1.tickLower + 60)); await fill("hi", String(st1.tickUpper + 60)); await act("sign-relay");
  check((await chain.state()).epochRebalances === m0.maxRebalancesPerEpoch - 1, "budget now fully used");
  await fill("lo", String(st1.tickLower + 120)); await fill("hi", String(st1.tickUpper + 120));
  await eventually(async () => (await text("preflight")).includes("TurnoverCount"), "pre-flight predicts TurnoverCount");
  await act("sign-relay", { expect: "TurnoverCount → strike recorded → curator QUARANTINED" });
  check((await chain.lastViolation()) === 4, "one move too many → TurnoverCount (2nd strike → quarantine)");
  await assertVault();
  await useWallet(OWNER);
  await act("loosen");
  await eventually(async () => (await tid("pending").count()) === 1, "looser mandate queued, countdown visible");
  const st2 = await chain.state();
  check(st2.hasPendingMandate && Number(st2.pendingMandateEta) > 0, "chain: pending mandate with ETA");
  check(await tid("execute-mandate").isDisabled(), "execute disabled before ETA");
  await shot("loosen-timelock");
  await tt("tt-1h");
  const band0 = (await chain.mandate()).bandLower;
  await act("execute-mandate");
  check((await chain.mandate()).bandLower === band0 - 6000, "after the exit window anyone executes: band widened on chain");
  await eventually(async () => (await stat("band")).startsWith(`[${band0 - 6000},`), "UI band updated");
  await act("propose-curator"); await tt("tt-1h"); await act("accept-curator");

  // --------------------------------------------------------------- 6. Reactive watchdog
  begin("6. Reactive sentinel: price shock → callback → freeze; LP exits while frozen");
  await segment("reactive");
  const rec0 = await pc.readContract({ address: dep.callback, abi: cbAbi, functionName: "shocksReceived" });
  await tid("swap-side").selectOption("weth"); await fill("swap-amt", "8");
  await act("swap");
  await eventually(async () => (await pc.readContract({ address: dep.callback, abi: cbAbi, functionName: "shocksReceived" })) > rec0, "relayer: RSC saw the Swap log, callback delivered", 30000);
  await eventually(async () => (await ui.breaker()).startsWith("Sentinel") && Number((await chain.state()).freezeReason) === 1, "UI + chain: breaker = Sentinel");
  await eventually(async () => Number(await stat("rsc-received")) === Number(rec0) + 1, "UI reactive panel shows the delivered callback");
  check(await tid("deposit").isDisabled(), "deposits paused while frozen");
  await shot("sentinel-frozen");
  await useWallet(CURATOR); await page.getByRole("button", { name: "Centre on spot" }).click();
  await act("sign-relay", { expect: "Frozen" });
  await useWallet(INJ);
  const shF = await chain.shares(LP);
  await fill("wd-pct", "50"); await act("withdraw");
  check((await chain.shares(LP)) < shF, "LP withdrew while frozen (exit never blocked)");
  await shot("withdraw-while-frozen");

  // --------------------------------------------------------------- 7. drawdown breaker
  begin("7. Drawdown breaker: crash → checkpoint trips → owner reset");
  await segment("drawdown");
  await useWallet(OWNER);
  await tt("tt-1h");
  await eventually(async () => (await ui.breaker()) === "armed", "sentinel freeze expired after its cooldown");
  await fill("swap-amt", "20"); await act("swap");
  await tt("tt-10m");
  await act("checkpoint");
  await eventually(async () => (await chain.state()).drawdownTripped === true && (await ui.breaker()).startsWith("Drawdown"), "chain drawdownTripped = true, UI breaker = Drawdown");
  await shot("drawdown-tripped");
  await useWallet(INJ); await fill("wd-pct", "100"); await act("withdraw");
  check((await chain.shares(LP)) === 0n, "LP fully exited while the drawdown breaker is active");
  await useWallet(CURATOR); await act("reset-breaker", { expect: "OwnableUnauthorizedAccount" });
  await useWallet(OWNER); await act("reset-breaker");
  await eventually(async () => (await ui.breaker()) === "armed" && Number((await chain.state()).freezeReason) === 0, "owner reset: breaker armed again");
  await shot("breaker-reset");

  if (VIDEO) {
    await segment("results", () => card("Results", process.env.RESULT_LINES ? JSON.parse(process.env.RESULT_LINES) : []));
    await segment("closing", () => card("Mandate Hook", ["Policy as code for managed Uniswap v4 liquidity.", "Curators act only inside the mandate. LPs can always leave."]));
    await segment("end");
  }
} catch (e) {
  if (flow) check(false, `aborted: ${e.message.split("\n")[0]}`);
  console.error(e);
  await page.screenshot({ path: path.join(SHOTS, "zz-failure.png"), fullPage: true }).catch(() => {});
}

const video = page.video();
await ctx.close(); await browser.close();
if (VIDEO) fs.writeFileSync(path.join(ROOT, "docs/demo/build/marks.json"), JSON.stringify({ video: await video.path(), marks }, null, 2));
fs.writeFileSync(path.join(SHOTS, "results.json"), JSON.stringify(results, null, 2));
const failed = results.filter((r) => !r.ok);
console.log(`\n${results.length - failed.length}/${results.length} flows passed`);
process.exit(failed.length ? 1 : 0);
