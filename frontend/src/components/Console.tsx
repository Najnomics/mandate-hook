"use client";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { isAddress, maxUint256, parseEventLogs, type Abi, type Address, type Hex } from "viem";
import hookAbiJson from "@/abi/MandateHook.json";
import lensAbiJson from "@/abi/MandateLens.json";
import erc20AbiJson from "@/abi/MockERC20.json";
import routerAbiJson from "@/abi/IUniswapV4Router04.json";
import rscAbiJson from "@/abi/MandateSentinelReactive.json";
import cbAbiJson from "@/abi/MandateSentinelCallback.json";
import {
  ANVIL_KEYS, CHAIN_NAMES, DEPLOYMENTS, INJECTED, defaultChainId, explorerAddress, explorerTx, injectedProvider,
  injectedSigner, localSigner, publicClientFor, switchInjected, type Signer,
} from "@/lib/chain";
import { FREEZE, VIOLATIONS, VIOLATION_HELP, align, checkIntent, fmt, parseAmount, wethPrice, type Mandate } from "@/lib/mandate";
import { revertReason } from "@/lib/errors";
import { RangeBar } from "./RangeBar";

const hookAbi = hookAbiJson as Abi, lensAbi = lensAbiJson as Abi, erc20Abi = erc20AbiJson as Abi;
const routerAbi = routerAbiJson as Abi, rscAbi = rscAbiJson as Abi, cbAbi = cbAbiJson as Abi;
const ZERO = "0x0000000000000000000000000000000000000000";

type VaultState = {
  tickLower: number; tickUpper: number; positionLiquidity: bigint; idle0: bigint; idle1: bigint; totalShares: bigint;
  spotTick: number; referenceTick: number; navPerShare: bigint; hwmNavPerShare: bigint; curator: Address; nonce: bigint;
  strikes: number; quarantined: boolean; drawdownTripped: boolean; frozenUntil: bigint; freezeReason: number;
  epochStart: bigint; epochRebalances: number; epochShift: number; hasPendingMandate: boolean; pendingMandateEta: bigint;
  pendingCurator: Address; pendingCuratorEta: bigint; totalRebalances: bigint; totalViolations: bigint;
};
type Ev = { name: string; block: bigint; args: Record<string, unknown>; tx?: `0x${string}` };
type Acct = { t0: bigint; t1: bigint; shares: bigint; a0: bigint; a1: bigint; r0: bigint; r1: bigint; eth: bigint };
type Reactive = { swapsSeen: bigint; shocks: bigint; anchorTick: number; received: bigint } | null;

const INTENT_TYPES = {
  RebalanceIntent: [
    { name: "tickLower", type: "int24" }, { name: "tickUpper", type: "int24" },
    { name: "nonce", type: "uint256" }, { name: "deadline", type: "uint256" },
  ],
} as const;

export default function Console() {
  const chainIds = Object.keys(DEPLOYMENTS).map(Number);
  const [chainId, setChainId] = useState<number>(defaultChainId());
  const dep = DEPLOYMENTS[String(chainId)];
  const pc = useMemo(() => publicClientFor(chainId), [chainId]);
  const [signer, setSigner] = useState<Signer | null>(null);
  const [st, setSt] = useState<VaultState | null>(null);
  const [owner, setOwner] = useState<Address>(ZERO);
  const [mandate, setMandate] = useState<Mandate | null>(null);
  const [pending, setPending] = useState<Mandate | null>(null);
  const [now, setNow] = useState(0);
  const [acct, setAcct] = useState<Acct>({ t0: 0n, t1: 0n, shares: 0n, a0: 0n, a1: 0n, r0: 0n, r1: 0n, eth: 0n });
  const [reactive, setReactive] = useState<Reactive>(null);
  const [events, setEvents] = useState<Ev[]>([]);
  const [log, setLog] = useState<string[]>([]);
  const [readErr, setReadErr] = useState<string>("");
  const [lo, setLo] = useState("");
  const [hi, setHi] = useState("");
  const [depW, setDepW] = useState("1");
  const [depU, setDepU] = useState("3000");
  const [wdPct, setWdPct] = useState("100");
  const [swapAmt, setSwapAmt] = useState("1");
  const [swapSellWeth, setSwapSellWeth] = useState(true);
  const [newCurator, setNewCurator] = useState("");
  const [busy, setBusy] = useState<string>("");
  const lock = useRef(false);
  const eventCursor = useRef<bigint | null>(null);

  const [logTotal, setLogTotal] = useState(0);
  const [toast, setToast] = useState<{ text: string; ok: boolean; id: number } | null>(null);
  const say = (m: string) => {
    setLogTotal((n) => n + 1);
    if (/[✓✗]/.test(m)) {
      const id = Date.now();
      setToast({ text: m, ok: m.includes("✓"), id });
      setTimeout(() => setToast((t) => (t?.id === id ? null : t)), 6000);
    }
    setLog((l) => [`${new Date().toLocaleTimeString("en-GB")}  ${m}`, ...l].slice(0, 60));
  };
  const wethIs0 = dep ? dep.token0.toLowerCase() === dep.weth.toLowerCase() : true;
  const tokW = wethIs0 ? "t0" : "t1", tokU = wethIs0 ? "t1" : "t0";
  const wrongNetwork = !!signer && signer.walletChainId !== chainId;

  // ---------------------------------------------------------------- wallet persistence
  const connect = useCallback(async (label: string, request = true) => {
    try {
      const s = label === INJECTED ? await injectedSigner(chainId, request) : localSigner(chainId, label);
      setSigner(s);
      localStorage.setItem("mh.signer", label);
      if (request) say(`connected ${label} ${s.address.slice(0, 8)}…`);
    } catch (e) {
      if (request) say(`connect failed: ${(e as Error).message}`);
    }
  }, [chainId]);

  useEffect(() => {
    const saved = localStorage.getItem("mh.signer");
    if (saved && (saved === INJECTED || ANVIL_KEYS[saved]) && (saved === INJECTED || chainId === 31337)) connect(saved, false);
  }, [chainId, connect]);

  useEffect(() => {
    const eth = injectedProvider();
    if (!eth?.on || signer?.label !== INJECTED) return;
    const re = () => connect(INJECTED, false);
    eth.on("accountsChanged", re);
    eth.on("chainChanged", re);
    return () => { eth.removeListener?.("accountsChanged", re); eth.removeListener?.("chainChanged", re); };
  }, [signer?.label, connect]);

  // ---------------------------------------------------------------- reads
  const refresh = useCallback(async () => {
    if (!dep) return;
    const [s, m, p, o, blk] = await Promise.all([
      pc.readContract({ address: dep.lens, abi: lensAbi, functionName: "getVaultState", args: [dep.hook] }),
      pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "mandate" }),
      pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "pendingMandate" }),
      pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "owner" }),
      pc.getBlock(),
    ]);
    setSt(s as VaultState); setMandate(m as Mandate); setPending(p as Mandate); setOwner(o as Address);
    setNow(Number(blk.timestamp));
    if (signer) {
      const r = (address: Address, functionName: string, args: unknown[]) => pc.readContract({ address, abi: erc20Abi, functionName, args }) as Promise<bigint>;
      const [t0, t1, sh, a0, a1, r0, r1, eth] = await Promise.all([
        r(dep.token0, "balanceOf", [signer.address]), r(dep.token1, "balanceOf", [signer.address]),
        pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "balanceOf", args: [signer.address] }) as Promise<bigint>,
        r(dep.token0, "allowance", [signer.address, dep.hook]), r(dep.token1, "allowance", [signer.address, dep.hook]),
        r(dep.token0, "allowance", [signer.address, dep.swapRouter]), r(dep.token1, "allowance", [signer.address, dep.swapRouter]),
        pc.getBalance({ address: signer.address }),
      ]);
      setAcct({ t0, t1, shares: sh, a0, a1, r0, r1, eth });
    }
    if (dep.rsc && dep.callback) {
      try {
        const rscChain = dep.reactiveChainId ?? (chainId === 31337 ? 31337 : 5318007);
        const rscPc = rscChain === chainId ? pc : publicClientFor(rscChain);
        const [sw, sk, an, rc] = await Promise.all([
          rscPc.readContract({ address: dep.rsc, abi: rscAbi, functionName: "swapsSeen" }),
          rscPc.readContract({ address: dep.rsc, abi: rscAbi, functionName: "shocks" }),
          rscPc.readContract({ address: dep.rsc, abi: rscAbi, functionName: "anchorTick" }),
          pc.readContract({ address: dep.callback, abi: cbAbi, functionName: "shocksReceived" }),
        ]);
        setReactive({ swapsSeen: sw as bigint, shocks: sk as bigint, anchorTick: Number(an), received: rc as bigint });
      } catch {
        /* RSC lives on Lasna; a flaky testnet RPC should not blank the rest of the console. */
      }
    }
    try {
      const latest = blk.number;
      // Public Unichain Sepolia RPCs cap eth_getLogs at 1000 blocks. Anvil has no such cap.
      const maxSpan = chainId === 31337 ? 20_000n : 999n;
      const lookback = chainId === 31337 ? 20_000n : 7_992n; // first paint only: ~2 hours on Unichain
      const from = eventCursor.current != null
        ? eventCursor.current + 1n
        : (latest > lookback ? latest - lookback : 0n);
      if (from <= latest) {
        const keep = ["Rebalanced", "MandateViolation", "CuratorQuarantined", "BreakerTripped", "MandateQueued", "MandateUpdated", "MandateCancelled", "Deposited", "Withdrawn", "CuratorProposed", "CuratorAccepted", "CuratorRevoked", "BreakerReset", "Checkpoint"];
        const collected: { eventName: string; args?: Record<string, unknown>; blockNumber: bigint; transactionHash?: `0x${string}` }[] = [];
        for (let start = from; start <= latest; start += maxSpan) {
          const end = start + maxSpan - 1n > latest ? latest : start + maxSpan - 1n;
          const chunk = (await pc.getContractEvents({ address: dep.hook, abi: hookAbi, fromBlock: start, toBlock: end })) as unknown as typeof collected;
          collected.push(...chunk);
        }
        const mapped = collected.filter((l) => keep.includes(l.eventName)).map((l) => ({ name: l.eventName, block: l.blockNumber, args: l.args ?? {}, tx: l.transactionHash }));
        if (mapped.length) {
          setEvents((prev) => {
            const seen = new Set(prev.map((e) => `${e.tx ?? ""}:${e.name}:${e.block}`));
            const add = mapped.filter((e) => !seen.has(`${e.tx ?? ""}:${e.name}:${e.block}`));
            return [...add.reverse(), ...prev].slice(0, 40);
          });
        }
        eventCursor.current = latest;
      }
    } catch {
      /* Event backfill is best-effort on public RPCs. */
    }
    setReadErr("");
  }, [dep, pc, signer, chainId]);

  useEffect(() => { eventCursor.current = null; setEvents([]); }, [chainId, dep?.hook]);
  useEffect(() => {
    refresh().catch((e) => setReadErr(revertReason(e)));
    const id = setInterval(() => refresh().catch((e) => setReadErr(revertReason(e))), 4000);
    return () => clearInterval(id);
  }, [refresh]);

  useEffect(() => { if (st && lo === "" && hi === "") { setLo(String(st.tickLower)); setHi(String(st.tickUpper)); } }, [st, lo, hi]);

  // ---------------------------------------------------------------- writes
  /** Single-flight action runner: blocks double submits, decodes reverts, waits for receipts, refreshes. */
  async function act(label: string, steps: (() => Promise<Hex | null>)[], verdict?: (logs: { topics: Hex[]; data: Hex; address: Address }[]) => string | null) {
    if (lock.current) return say(`${label}: ignored, another action is in flight`);
    if (!signer) return say(`${label}: connect a wallet first`);
    if (wrongNetwork) return say(`${label}: wallet is on the wrong network`);
    lock.current = true; setBusy(label);
    try {
      for (const step of steps) {
        const h = await step();
        if (!h) continue;
        const r = await pc.waitForTransactionReceipt({ hash: h });
        if (r.status !== "success") throw new Error(`transaction ${h.slice(0, 10)} reverted`);
        const v = verdict?.(r.logs as never);
        if (v) { say(`${label}: ✗ ${v}`); return; }
      }
      say(`${label}: ✓ confirmed`);
    } catch (e) {
      say(`${label}: ✗ ${revertReason(e)}`);
    } finally {
      lock.current = false; setBusy("");
      await refresh().catch(() => {});
    }
  }

  /** Simulate (decoded revert reason, no gas wasted) then send. */
  const tx = (address: Address, abi: Abi, functionName: string, args: unknown[] = []) => async (): Promise<Hex> => {
    const account = signer!.local ?? signer!.address;
    await pc.simulateContract({ address, abi, functionName, args, account });
    return signer!.wallet.writeContract({ address, abi, functionName, args, account, chain: signer!.wallet.chain } as never);
  };

  async function signIntent(s: Signer, tl: number, tu: number) {
    const nonce = (await pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "intentNonce" })) as bigint;
    const message = { tickLower: tl, tickUpper: tu, nonce, deadline: BigInt(now + 1800) };
    const domain = { name: "MandateHook", version: "1", chainId, verifyingContract: dep.hook } as const;
    const signature = s.local
      ? await s.local.signTypedData({ domain, types: INTENT_TYPES, primaryType: "RebalanceIntent", message })
      : await s.wallet.signTypedData({ account: s.address, domain, types: INTENT_TYPES, primaryType: "RebalanceIntent", message });
    return { message, signature };
  }

  /** `who` signs the intent (curator key, or a thief holding it); the connected account relays as keeper. */
  function submitIntent(tl: number, tu: number, label: string, who?: Signer) {
    return act(label, [async () => {
      const s = who ?? signer!;
      const { message, signature } = await signIntent(s, tl, tu);
      say(`${label}: ${s.label} signed EIP-712 intent [${tl}, ${tu}] nonce ${message.nonce}`);
      const sim = await pc.simulateContract({ address: dep.hook, abi: hookAbi, functionName: "executeIntent", args: [message, signature], account: signer!.local ?? signer!.address });
      const [ok, v] = sim.result as [boolean, number];
      say(`${label}: pre-flight → ${ok ? "EXECUTES" : `BLOCKED: ${VIOLATIONS[v]} (${VIOLATION_HELP[v]}) → strike`}`);
      return signer!.wallet.writeContract({ address: dep.hook, abi: hookAbi, functionName: "executeIntent", args: [message, signature], account: signer!.local ?? signer!.address, chain: signer!.wallet.chain } as never);
    }], (logs) => {
      // The tx succeeds either way; the hook's events say whether the move happened or was blocked as a strike.
      const evs = parseEventLogs({ abi: hookAbi, logs: logs as never }) as unknown as { eventName: string; args: Record<string, unknown> }[];
      const v = evs.find((e) => e.eventName === "MandateViolation");
      if (!v) return null;
      const q = evs.some((e) => e.eventName === "CuratorQuarantined");
      return `blocked on-chain: ${VIOLATIONS[Number(v.args.reason)]} → strike recorded${q ? " → curator QUARANTINED" : ""}`;
    });
  }

  const curatorSigner = () => (chainId === 31337 ? localSigner(chainId, "Curator (anvil #1)") : signer!);

  async function timeTravel(sec: number) {
    if (lock.current) return;
    await pc.request({ method: "evm_increaseTime" as never, params: [sec] as never });
    await pc.request({ method: "evm_mine" as never, params: [] as never });
    say(`anvil: time +${sec / 60} min`);
    refresh();
  }

  // ---------------------------------------------------------------- validated LP / trader actions
  function deposit() {
    const w = parseAmount(depW), u = parseAmount(depU);
    if (w.err || u.err) return say(`Deposit: ✗ ${w.err ? `mWETH ${w.err}` : `mUSDC ${u.err}`}`);
    const [a0, a1] = wethIs0 ? [w.wei!, u.wei!] : [u.wei!, w.wei!];
    if (acct.t0 < a0 || acct.t1 < a1) return say(`Deposit: ✗ insufficient balance (have ${fmt(acct[tokW])} mWETH / ${fmt(acct[tokU])} mUSDC). Use "Mint test tokens"`);
    if (acct.a0 < a0 || acct.a1 < a1) return say(`Deposit: ✗ vault not approved for these amounts; click "Approve vault"`);
    act("Deposit", [tx(dep.hook, hookAbi, "deposit", [a0, a1, 0n, signer!.address])]);
  }

  function withdraw() {
    const pct = Number(wdPct);
    if (!Number.isFinite(pct) || pct <= 0 || pct > 100) return say("Withdraw: ✗ percentage must be in (0, 100]");
    if (acct.shares === 0n) return say("Withdraw: ✗ you hold no vault shares");
    const shares = pct === 100 ? acct.shares : (acct.shares * BigInt(Math.round(pct * 100))) / 10000n;
    if (shares === 0n) return say("Withdraw: ✗ amount rounds to 0 shares");
    act(`Withdraw ${pct}%`, [tx(dep.hook, hookAbi, "withdraw", [shares, 0n, 0n, signer!.address])]);
  }

  function swap() {
    const a = parseAmount(swapAmt);
    if (a.err) return say(`Swap: ✗ ${a.err}`);
    const sellToken0 = swapSellWeth === wethIs0;
    const bal = sellToken0 ? acct.t0 : acct.t1, alw = sellToken0 ? acct.r0 : acct.r1;
    if (bal < a.wei!) return say(`Swap: ✗ insufficient ${swapSellWeth ? "mWETH" : "mUSDC"} balance`);
    const steps: (() => Promise<Hex | null>)[] = [];
    if (alw < a.wei!) steps.push(tx(sellToken0 ? dep.token0 : dep.token1, erc20Abi, "approve", [dep.swapRouter, maxUint256]));
    const key = { currency0: dep.token0, currency1: dep.token1, fee: 3000, tickSpacing: 60, hooks: dep.hook };
    steps.push(tx(dep.swapRouter, routerAbi, "swapExactTokensForTokens", [a.wei!, 0n, sellToken0, key, "0x", signer!.address, BigInt(now + 3600)]));
    act(`Swap sell ${swapAmt} ${swapSellWeth ? "mWETH" : "mUSDC"}`, steps);
  }

  if (!dep) return <main className="wrap"><h1>Mandate Hook</h1><p>No deployment found. Run <code>npm run sync</code> after deploying.</p></main>;

  const loN = Number(lo), hiN = Number(hi);
  const preflight = mandate && st ? checkIntent(mandate, 60, loN, hiN, st.tickLower, st.tickUpper, st.epochRebalances, st.epochShift) : 0;
  const deviation = st ? Math.abs(st.spotTick - st.referenceTick) : 0;
  const frozen = !!st && st.freezeReason !== 0;
  const navDd = st && st.hwmNavPerShare > 0n ? Number(((st.hwmNavPerShare - st.navPerShare) * 10000n) / st.hwmNavPerShare) / 100 : 0;
  const isOwner = signer?.address.toLowerCase() === owner.toLowerCase();
  const isCurator = !!st && signer?.address.toLowerCase() === st.curator.toLowerCase();
  const role = !signer ? "not connected" : [isOwner && "owner", isCurator && "curator", acct.shares > 0n && "LP"].filter(Boolean).join(" · ") || "visitor";
  const dis = !!busy || !signer || wrongNetwork;

  return (
    <main className="wrap">
      <header className="top">
        <div>
          <h1>Mandate Hook <span className="tag">Uniswap v4 · UHI11</span></h1>
          <p className="sub">An investment policy a curator key physically cannot break. Off-mandate moves become strikes; strikes quarantine the key; LPs can always exit.</p>
        </div>
        <div className="col">
          <select data-testid="chain" value={chainId} onChange={(e) => { setChainId(Number(e.target.value)); setSigner(null); setLo(""); setHi(""); }}>
            {chainIds.map((c) => <option key={c} value={c}>{CHAIN_NAMES[c] ?? c}</option>)}
          </select>
          <select data-testid="wallet" value={signer?.label ?? ""} onChange={(e) => connect(e.target.value)}>
            <option value="" disabled>Connect / act as…</option>
            {chainId === 31337 && Object.keys(ANVIL_KEYS).map((k) => <option key={k}>{k}</option>)}
            <option>{INJECTED}</option>
          </select>
          <div className="muted small" data-testid="whoami">{signer ? `${signer.address.slice(0, 6)}…${signer.address.slice(-4)} · ${role} · ${fmt(acct.eth, 18, 3)} ETH` : "read-only"}</div>
        </div>
      </header>

      {wrongNetwork && (
        <div className="banner" data-testid="wrong-network">
          Wallet is on chain {signer!.walletChainId}, this deployment is on {CHAIN_NAMES[chainId]} ({chainId}). Actions are disabled.
          <button onClick={async () => { try { await switchInjected(chainId); await connect(INJECTED, false); } catch (e) { say(revertReason(e)); } }}>Switch network</button>
        </div>
      )}
      {readErr && <div className="banner" data-testid="read-error">Cannot read chain: {readErr}</div>}
      {busy && <div className="busy" data-testid="busy">⏳ {busy}…</div>}
      {toast && !busy && <div className={`toast ${toast.ok ? "ok" : "err"}`} data-testid="toast">{toast.text}</div>}

      {st && mandate && (
        <>
          <section className="status">
            <Stat id="price" k="WETH price (spot)" v={`$${wethPrice(st.spotTick, wethIs0).toFixed(2)}`} />
            <Stat id="ticks" k="Spot / EMA tick" v={`${st.spotTick} / ${st.referenceTick}`} warn={deviation > mandate.maxOracleDeviation} />
            <Stat id="drawdown" k="NAV/share vs HWM" v={`${navDd > 0 ? "-" : "+"}${Math.abs(navDd).toFixed(2)}%`} warn={navDd * 100 > mandate.maxDrawdownBps} />
            <Stat id="strikes" k="Curator strikes" v={`${st.strikes} / ${mandate.maxStrikes}`} warn={st.strikes > 0} />
            <Stat id="curator" k="Curator" v={st.curator === ZERO ? "revoked (passive)" : st.quarantined ? "QUARANTINED" : "active"} warn={st.quarantined || st.curator === ZERO} />
            <Stat id="breaker" k="Breaker" v={frozen ? `${FREEZE[st.freezeReason]}${st.freezeReason === 1 ? ` (${Math.max(0, Number(st.frozenUntil) - now)}s)` : ""}` : "armed"} warn={frozen} />
          </section>

          <section className="card">
            <h2>Mandate & position</h2>
            <RangeBar mandate={mandate} st={st} proposedLo={loN} proposedHi={hiN} />
            <div className="grid4">
              <Stat id="band" k="Allowed band" v={`[${mandate.bandLower}, ${mandate.bandUpper}]`} />
              <Stat id="range" k="Current range" v={`[${st.tickLower}, ${st.tickUpper}]`} />
              <Stat id="width" k="Width" v={`${mandate.minWidth}–${mandate.maxWidth} ticks`} />
              <Stat id="epoch" k="Epoch turnover" v={`${st.epochRebalances}/${mandate.maxRebalancesPerEpoch} moves · ${st.epochShift}/${mandate.maxShiftPerEpoch} ticks`} />
              <Stat id="exitwindow" k="Exit window" v={`${mandate.exitWindow / 60} min`} />
              <Stat id="maxdd" k="Max drawdown" v={`${mandate.maxDrawdownBps / 100}%`} />
              <Stat id="counts" k="Rebalances / violations" v={`${st.totalRebalances} / ${st.totalViolations}`} />
              <Stat id="tvl" k="Vault" v={`${fmt(st.totalShares, 18, 1)} shares · L=${fmt(st.positionLiquidity, 18, 1)}`} />
            </div>
          </section>

          <div className="cols">
            <section className="card">
              <h2>Curator console</h2>
              <p className="muted">The curator never touches funds. It signs an EIP-712 intent; any keeper relays it; the hook enforces the mandate.</p>
              <div className="row">
                <label>tickLower <input data-testid="lo" value={lo} onChange={(e) => setLo(e.target.value)} /></label>
                <label>tickUpper <input data-testid="hi" value={hi} onChange={(e) => setHi(e.target.value)} /></label>
                <button onClick={() => { const c = align(st.spotTick, 60); setLo(String(c - 900)); setHi(String(c + 900)); }}>Centre on spot</button>
              </div>
              <p data-testid="preflight">Pre-flight: <b className={preflight ? "bad" : "good"}>{VIOLATIONS[preflight]}</b> <span className="muted">({VIOLATION_HELP[preflight]})</span>
                {deviation > mandate.maxOracleDeviation && <b className="bad"> · market unstable: spot is {deviation} ticks from EMA, will revert</b>}</p>
              <button data-testid="sign-relay" disabled={dis || !Number.isInteger(loN) || !Number.isInteger(hiN) || lo === "" || hi === ""} onClick={() => submitIntent(loN, hiN, "Rebalance", curatorSigner())}>Sign as curator & relay</button>
            </section>

            <section className="card red">
              <h2>Red team: stolen curator key</h2>
              <p className="muted">Signed with the <b>real</b> curator key, so the signatures are valid. The mandate still blocks them and each attempt is a strike.</p>
              <div className="stack">
                <button data-testid="rt-outofband" disabled={dis} onClick={() => submitIntent(mandate.bandLower - 6000, mandate.bandLower - 3000, "Dump range below band", curatorSigner())}>Park liquidity far out of band</button>
                <button data-testid="rt-narrow" disabled={dis} onClick={() => { const c = align(st.spotTick, 60); submitIntent(c - 60, c + 60, "Ultra-narrow range", curatorSigner()); }}>Ultra-narrow range (too thin)</button>
                <button data-testid="rt-wide" disabled={dis} onClick={() => submitIntent(mandate.bandLower, mandate.bandUpper, "Whole band", curatorSigner())}>Whole band in one move (too wide)</button>
                <button data-testid="rt-misaligned" disabled={dis} onClick={() => submitIntent(st.tickLower + 7, st.tickUpper, "Misaligned ticks", curatorSigner())}>Misaligned ticks (not ×60)</button>
                <button data-testid="rt-jump" disabled={dis} onClick={() => { const w = Math.floor((st.tickUpper - st.tickLower) / 120) * 60; const c = align((st.tickLower + st.tickUpper) / 2 + (mandate.maxShiftPerEpoch - st.epochShift) + 600, 60); submitIntent(c - w, c + w, "Big jump", curatorSigner()); }}>Jump the centre (turnover budget)</button>
                {chainId === 31337 && <button data-testid="rt-forged" disabled={dis} onClick={() => submitIntent(st.tickLower - 60, st.tickUpper - 60, "Forged signature", localSigner(chainId, "Random attacker / new LP (anvil #2)"))}>Forge with a random key (reverts, no strike)</button>}
              </div>
            </section>
          </div>

          <div className="cols">
            <section className="card">
              <h2>LP vault</h2>
              <p className="muted" data-testid="balances">Your shares: {fmt(acct.shares, 18, 2)} · mWETH {fmt(acct[tokW])} · mUSDC {fmt(acct[tokU], 18, 2)}</p>
              <div className="row">
                <button data-testid="mint" disabled={dis} onClick={() => act("Mint test tokens", [tx(dep.weth, erc20Abi, "mint", [signer!.address, 10n * 10n ** 18n]), tx(dep.usdc, erc20Abi, "mint", [signer!.address, 30000n * 10n ** 18n])])}>Mint 10 mWETH + 30k mUSDC</button>
                <button data-testid="approve" disabled={dis} onClick={() => act("Approve vault", [tx(dep.token0, erc20Abi, "approve", [dep.hook, maxUint256]), tx(dep.token1, erc20Abi, "approve", [dep.hook, maxUint256])])}>Approve vault {acct.a0 > 0n && acct.a1 > 0n ? "✓" : ""}</button>
              </div>
              <div className="row">
                <label>max mWETH <input data-testid="dep-weth" value={depW} onChange={(e) => setDepW(e.target.value)} /></label>
                <label>max mUSDC <input data-testid="dep-usdc" value={depU} onChange={(e) => setDepU(e.target.value)} /></label>
                <button data-testid="deposit" disabled={dis || frozen} title={frozen ? "deposits pause while a breaker is active" : ""} onClick={deposit}>Deposit</button>
              </div>
              <div className="row">
                <label>withdraw % <input data-testid="wd-pct" value={wdPct} onChange={(e) => setWdPct(e.target.value)} /></label>
                <button data-testid="withdraw" disabled={dis} onClick={withdraw}>Withdraw (works even when frozen)</button>
              </div>
            </section>

            <section className="card">
              <h2>Trader {dep.rsc && <span className="muted small">· swaps are watched by the Reactive sentinel</span>}</h2>
              <div className="row">
                <label>sell <select data-testid="swap-side" value={swapSellWeth ? "weth" : "usdc"} onChange={(e) => setSwapSellWeth(e.target.value === "weth")}><option value="weth">mWETH</option><option value="usdc">mUSDC</option></select></label>
                <label>amount <input data-testid="swap-amt" value={swapAmt} onChange={(e) => setSwapAmt(e.target.value)} /></label>
                <button data-testid="swap" disabled={dis} onClick={swap}>Swap</button>
              </div>
              {reactive && (
                <div className="grid2" data-testid="reactive">
                  <Stat id="rsc-swaps" k="Sentinel swaps seen" v={String(reactive.swapsSeen)} />
                  <Stat id="rsc-anchor" k="Shock anchor tick (±300)" v={String(reactive.anchorTick)} />
                  <Stat id="rsc-shocks" k="Shocks detected (RSC)" v={String(reactive.shocks)} warn={reactive.shocks > 0n} />
                  <Stat id="rsc-received" k="Callbacks delivered" v={String(reactive.received)} warn={reactive.received > 0n} />
                </div>
              )}
            </section>
          </div>

          <div className="cols">
            <section className="card">
              <h2>Governance</h2>
              {st.hasPendingMandate && pending ? (
                <div className="pending" data-testid="pending">
                  <b>Looser mandate queued</b>: band [{pending.bandLower}, {pending.bandUpper}], maxWidth {pending.maxWidth}.
                  <div className="countdown" data-testid="countdown">{Math.max(0, Number(st.pendingMandateEta) - now)}s until it can execute. LPs who disagree can exit now.</div>
                  <div className="row">
                    <button data-testid="execute-mandate" disabled={dis || Number(st.pendingMandateEta) > now} onClick={() => act("Execute mandate", [tx(dep.hook, hookAbi, "executeMandate")])}>Execute (anyone, after ETA)</button>
                    <button data-testid="cancel-mandate" disabled={dis} onClick={() => act("Cancel mandate", [tx(dep.hook, hookAbi, "cancelMandate")])}>Cancel (owner)</button>
                  </div>
                </div>
              ) : <p className="muted">No pending change. Tightening applies instantly; loosening waits out the exit window.</p>}
              <div className="stack">
                <button data-testid="loosen" disabled={dis} onClick={() => act("Propose looser mandate", [tx(dep.hook, hookAbi, "proposeMandate", [{ ...mandate, bandLower: mandate.bandLower - 6000, bandUpper: mandate.bandUpper + 6000 }])])}>Owner: widen band by 6000 ticks (timelocked)</button>
                <button data-testid="tighten" disabled={dis} onClick={() => act("Tighten mandate", [tx(dep.hook, hookAbi, "proposeMandate", [{ ...mandate, maxRebalancesPerEpoch: Math.max(1, mandate.maxRebalancesPerEpoch - 1) }])])}>Owner: cut rebalances/epoch by 1 (instant)</button>
                <button data-testid="checkpoint" disabled={dis} onClick={() => act("Drawdown checkpoint", [tx(dep.hook, hookAbi, "checkpoint")])}>Run drawdown checkpoint (anyone)</button>
                <button data-testid="reset-breaker" disabled={dis} onClick={() => act("Reset breaker", [tx(dep.hook, hookAbi, "resetBreaker")])}>Owner: reset breaker</button>
              </div>
              <h3>Curator key</h3>
              <div className="row">
                <button data-testid="revoke" disabled={dis} onClick={() => act("Revoke curator", [tx(dep.hook, hookAbi, "revokeCurator")])}>Owner: revoke (instant)</button>
                <label>new curator <input data-testid="new-curator" className="wide" placeholder="0x…" value={newCurator} onChange={(e) => setNewCurator(e.target.value)} /></label>
                <button data-testid="propose-curator" disabled={dis} onClick={() => isAddress(newCurator) ? act("Propose curator", [tx(dep.hook, hookAbi, "proposeCurator", [newCurator])]) : say("Propose curator: ✗ not a valid address")}>Propose (timelocked)</button>
              </div>
              {st.pendingCurator !== ZERO && (
                <div className="pending" data-testid="pending-curator">New curator {st.pendingCurator.slice(0, 10)}… in {Math.max(0, Number(st.pendingCuratorEta) - now)}s
                  <button data-testid="accept-curator" disabled={dis || Number(st.pendingCuratorEta) > now} onClick={() => act("Accept curator", [tx(dep.hook, hookAbi, "acceptCurator")])}>Accept (anyone, after ETA)</button>
                </div>
              )}
              {chainId === 31337 && <div className="row"><button data-testid="tt-10m" onClick={() => timeTravel(600)}>Anvil: +10 min</button><button data-testid="tt-1h" onClick={() => timeTravel(3600)}>Anvil: +1 hour</button></div>}
            </section>

            <section className="card">
              <h2>On-chain event feed</h2>
              <ul className="feed" data-testid="events">
                {events.map((e, i) => (
                  <li key={i} className={["MandateViolation", "CuratorQuarantined", "BreakerTripped", "CuratorRevoked"].includes(e.name) ? "bad" : ""}>
                    <b>{e.name}</b> <span className="muted">#{String(e.block)}</span>{" "}
                    {e.tx && explorerTx(chainId, e.tx) && <a className="muted" href={explorerTx(chainId, e.tx)} target="_blank" rel="noreferrer">tx</a>}{" "}
                    {e.name === "MandateViolation" && <>{VIOLATIONS[Number(e.args.reason)]} [{String(e.args.tickLower)}, {String(e.args.tickUpper)}]</>}
                    {e.name === "Rebalanced" && <>[{String(e.args.oldLower)}, {String(e.args.oldUpper)}] → [{String(e.args.newLower)}, {String(e.args.newUpper)}]</>}
                    {e.name === "BreakerTripped" && <>{FREEZE[Number(e.args.reason)]}</>}
                    {(e.name === "Deposited" || e.name === "Withdrawn") && <>{fmt(e.args.shares as bigint, 18, 2)} shares</>}
                  </li>
                ))}
              </ul>
              <h2 style={{ marginTop: 14 }}>Session log</h2>
              <ul className="feed mono" data-testid="log" data-total={logTotal}>{log.map((l, i) => <li key={i}>{l}</li>)}</ul>
            </section>
          </div>
          <footer className="muted" data-testid="contracts">
            Hook{" "}
            {explorerAddress(chainId, dep.hook)
              ? <a href={explorerAddress(chainId, dep.hook)} target="_blank" rel="noreferrer">{dep.hook}</a>
              : dep.hook}
            {" · "}Lens{" "}
            {explorerAddress(chainId, dep.lens)
              ? <a href={explorerAddress(chainId, dep.lens)} target="_blank" rel="noreferrer">{dep.lens.slice(0, 10)}…</a>
              : `${dep.lens.slice(0, 10)}…`}
            {" · "}Pool {dep.poolId.slice(0, 10)}… · owner {owner.slice(0, 8)}… · nonce {String(st.nonce)}
          </footer>
        </>
      )}
    </main>
  );
}

function Stat({ id, k, v, warn }: { id: string; k: string; v: string; warn?: boolean }) {
  return <div className={`stat ${warn ? "warn" : ""}`} data-testid={`stat-${id}`}><div className="k">{k}</div><div className="v">{v}</div></div>;
}
