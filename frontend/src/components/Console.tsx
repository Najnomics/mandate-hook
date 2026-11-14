"use client";
import { useCallback, useEffect, useMemo, useState } from "react";
import { maxUint256, parseEther, type Address, type Hex } from "viem";
import hookAbi from "@/abi/MandateHook.json";
import lensAbi from "@/abi/MandateLens.json";
import erc20Abi from "@/abi/MockERC20.json";
import { ANVIL_KEYS, DEPLOYMENTS, injectedSigner, localSigner, publicClientFor, type Signer } from "@/lib/chain";
import { FREEZE, VIOLATIONS, align, checkIntent, fmt, wethPrice, type Mandate } from "@/lib/mandate";
import { RangeBar } from "./RangeBar";

type VaultState = {
  tickLower: number; tickUpper: number; positionLiquidity: bigint; idle0: bigint; idle1: bigint; totalShares: bigint;
  spotTick: number; referenceTick: number; navPerShare: bigint; hwmNavPerShare: bigint; curator: Address; nonce: bigint;
  strikes: number; quarantined: boolean; drawdownTripped: boolean; frozenUntil: bigint; freezeReason: number;
  epochStart: bigint; epochRebalances: number; epochShift: number; hasPendingMandate: boolean; pendingMandateEta: bigint;
  pendingCurator: Address; pendingCuratorEta: bigint; totalRebalances: bigint; totalViolations: bigint;
};
type Ev = { name: string; block: bigint; tx: Hex; args: Record<string, unknown> };

const INTENT_TYPES = {
  RebalanceIntent: [
    { name: "tickLower", type: "int24" }, { name: "tickUpper", type: "int24" },
    { name: "nonce", type: "uint256" }, { name: "deadline", type: "uint256" },
  ],
} as const;

export default function Console() {
  const chainIds = Object.keys(DEPLOYMENTS).map(Number);
  const [chainId, setChainId] = useState<number>(chainIds.includes(11155111) ? 11155111 : chainIds[0] ?? 31337);
  const dep = DEPLOYMENTS[String(chainId)];
  const pc = useMemo(() => publicClientFor(chainId), [chainId]);
  const [signer, setSigner] = useState<Signer | null>(null);
  const [st, setSt] = useState<VaultState | null>(null);
  const [mandate, setMandate] = useState<Mandate | null>(null);
  const [pending, setPending] = useState<Mandate | null>(null);
  const [now, setNow] = useState<number>(0);
  const [bals, setBals] = useState({ t0: 0n, t1: 0n, shares: 0n });
  const [events, setEvents] = useState<Ev[]>([]);
  const [log, setLog] = useState<string[]>([]);
  const [lo, setLo] = useState(0);
  const [hi, setHi] = useState(0);
  const [dep0, setDep0] = useState("1");
  const [dep1, setDep1] = useState("3000");
  const [busy, setBusy] = useState(false);

  const say = (m: string) => setLog((l) => [`${new Date().toLocaleTimeString()}  ${m}`, ...l].slice(0, 40));
  const wethIs0 = dep ? dep.token0.toLowerCase() === dep.weth.toLowerCase() : true;

  const refresh = useCallback(async () => {
    if (!dep) return;
    const [s, m, p, blk] = await Promise.all([
      pc.readContract({ address: dep.lens, abi: lensAbi, functionName: "getVaultState", args: [dep.hook] }),
      pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "mandate" }),
      pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "pendingMandate" }),
      pc.getBlock(),
    ]);
    setSt(s as VaultState);
    setMandate(m as Mandate);
    setPending(p as Mandate);
    setNow(Number(blk.timestamp));
    if (signer) {
      const [t0, t1, sh] = await Promise.all([
        pc.readContract({ address: dep.token0, abi: erc20Abi, functionName: "balanceOf", args: [signer.address] }),
        pc.readContract({ address: dep.token1, abi: erc20Abi, functionName: "balanceOf", args: [signer.address] }),
        pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "balanceOf", args: [signer.address] }),
      ]);
      setBals({ t0: t0 as bigint, t1: t1 as bigint, shares: sh as bigint });
    }
    const latest = blk.number;
    const from = latest > 9000n ? latest - 9000n : 0n;
    const logs = (await pc.getContractEvents({ address: dep.hook, abi: hookAbi as never, fromBlock: from, toBlock: latest })) as unknown as { eventName: string; args?: Record<string, unknown>; blockNumber: bigint | null; transactionHash: Hex | null }[];
    const keep = ["Rebalanced", "MandateViolation", "CuratorQuarantined", "BreakerTripped", "MandateQueued", "MandateUpdated", "Deposited", "Withdrawn", "CuratorProposed", "CuratorAccepted", "BreakerReset"];
    setEvents(
      logs.filter((l) => keep.includes(l.eventName as string)).reverse().slice(0, 30)
        .map((l) => ({ name: l.eventName as string, block: l.blockNumber!, tx: l.transactionHash!, args: (l.args ?? {}) as Record<string, unknown> })),
    );
  }, [dep, pc, signer]);

  useEffect(() => {
    refresh().catch((e) => say(`read failed: ${e.shortMessage ?? e.message}`));
    const id = setInterval(() => refresh().catch(() => {}), 4000);
    return () => clearInterval(id);
  }, [refresh]);

  useEffect(() => {
    if (st && lo === 0 && hi === 0) { setLo(st.tickLower); setHi(st.tickUpper); }
  }, [st, lo, hi]);

  async function send(label: string, fn: () => Promise<Hex>) {
    setBusy(true);
    try {
      const h = await fn();
      say(`${label}: sent ${h.slice(0, 10)}…`);
      const r = await pc.waitForTransactionReceipt({ hash: h });
      say(`${label}: ${r.status}`);
    } catch (e: unknown) {
      const err = e as { shortMessage?: string; message: string };
      say(`${label}: REVERTED: ${err.shortMessage ?? err.message}`);
    } finally {
      setBusy(false);
      refresh().catch(() => {});
    }
  }

  const write = (address: Address, abi: unknown, functionName: string, args: unknown[]) => () =>
    signer!.wallet.writeContract({ address, abi: abi as never, functionName, args, account: signer!.local ?? signer!.address, chain: signer!.wallet.chain } as never);

  async function signIntent(s: Signer, tl: number, tu: number) {
    const nonce = (await pc.readContract({ address: dep.hook, abi: hookAbi, functionName: "intentNonce" })) as bigint;
    const message = { tickLower: tl, tickUpper: tu, nonce, deadline: BigInt(now + 1800) };
    const domain = { name: "MandateHook", version: "1", chainId, verifyingContract: dep.hook } as const;
    const signature = s.local
      ? await s.local.signTypedData({ domain, types: INTENT_TYPES, primaryType: "RebalanceIntent", message })
      : await s.wallet.signTypedData({ account: s.address, domain, types: INTENT_TYPES, primaryType: "RebalanceIntent", message });
    return { message, signature };
  }

  /** Curator (or a thief holding the curator key) signs; the connected account relays as keeper. */
  async function submitIntent(tl: number, tu: number, label: string, signerOverride?: Signer) {
    if (!signer) return say("connect first");
    const s = signerOverride ?? signer;
    try {
      const { message, signature } = await signIntent(s, tl, tu);
      say(`${label}: ${s.label} signed EIP-712 intent [${tl}, ${tu}] nonce ${message.nonce}`);
      const sim = await pc.simulateContract({ address: dep.hook, abi: hookAbi, functionName: "executeIntent", args: [message, signature], account: signer.address });
      const [ok, v] = sim.result as [boolean, number];
      say(`${label}: pre-flight → ${ok ? "EXECUTES" : `BLOCKED (${VIOLATIONS[v]}) → strike`}`);
      await send(label, write(dep.hook, hookAbi, "executeIntent", [message, signature]));
    } catch (e: unknown) {
      const err = e as { shortMessage?: string; message: string; cause?: { data?: { errorName?: string } } };
      const name = err.cause?.data?.errorName;
      say(`${label}: reverted before execution${name ? `: ${name}` : ""} (${err.shortMessage ?? err.message})`);
    }
  }

  const curatorSigner = () => (chainId === 31337 ? localSigner(chainId, "Curator (anvil #1)") : signer!);

  async function timeTravel(sec: number) {
    await pc.request({ method: "evm_increaseTime" as never, params: [sec] as never });
    await pc.request({ method: "evm_mine" as never, params: [] as never });
    say(`anvil: +${sec}s`);
    refresh();
  }

  if (!dep) return <main className="wrap"><h1>Mandate Hook</h1><p>No deployment found. Run <code>npm run sync</code> after deploying.</p></main>;

  const preflight = mandate && st ? checkIntent(mandate, 60, lo, hi, st.tickLower, st.tickUpper, st.epochRebalances, st.epochShift) : 0;
  const deviation = st ? Math.abs(st.spotTick - st.referenceTick) : 0;
  const frozen = st && st.freezeReason !== 0;
  const navDd = st && st.hwmNavPerShare > 0n ? 100 - Number((st.navPerShare * 10000n) / st.hwmNavPerShare) / 100 : 0;

  return (
    <main className="wrap">
      <header className="top">
        <div>
          <h1>Mandate Hook <span className="tag">Uniswap v4 · UHI11</span></h1>
          <p className="sub">An investment policy a curator key physically cannot break. Off-mandate moves become strikes; strikes quarantine the key; LPs can always exit.</p>
        </div>
        <div className="col">
          <select value={chainId} onChange={(e) => { setChainId(Number(e.target.value)); setSigner(null); setLo(0); setHi(0); }}>
            {chainIds.map((c) => <option key={c} value={c}>{c === 31337 ? "Anvil (local)" : c === 11155111 ? "Ethereum Sepolia" : c === 1301 ? "Unichain Sepolia" : c}</option>)}
          </select>
          {chainId === 31337 ? (
            <select value={signer?.label ?? ""} onChange={(e) => setSigner(localSigner(chainId, e.target.value))}>
              <option value="" disabled>Act as…</option>
              {Object.keys(ANVIL_KEYS).map((k) => <option key={k}>{k}</option>)}
            </select>
          ) : (
            <button onClick={async () => { try { setSigner(await injectedSigner(chainId)); } catch (e) { say((e as Error).message); } }}>
              {signer ? `${signer.address.slice(0, 6)}…${signer.address.slice(-4)}` : "Connect wallet"}
            </button>
          )}
        </div>
      </header>

      {st && mandate && (
        <>
          <section className="status">
            <Stat k="WETH price (spot)" v={`$${wethPrice(st.spotTick, wethIs0).toFixed(2)}`} />
            <Stat k="Spot / EMA tick" v={`${st.spotTick} / ${st.referenceTick}`} warn={deviation > mandate.maxOracleDeviation} />
            <Stat k="NAV/share vs HWM" v={`${navDd > 0 ? "-" : "+"}${Math.abs(navDd).toFixed(2)}%`} warn={navDd * 100 > mandate.maxDrawdownBps} />
            <Stat k="Curator strikes" v={`${st.strikes} / ${mandate.maxStrikes}`} warn={st.strikes > 0} />
            <Stat k="Curator" v={st.curator === "0x0000000000000000000000000000000000000000" ? "revoked (passive)" : st.quarantined ? "QUARANTINED" : "active"} warn={st.quarantined} />
            <Stat k="Breaker" v={frozen ? `${FREEZE[st.freezeReason]}${st.freezeReason === 1 ? ` (${Math.max(0, Number(st.frozenUntil) - now)}s)` : ""}` : "armed"} warn={!!frozen} />
          </section>

          <section className="card">
            <h2>Mandate & position</h2>
            <RangeBar mandate={mandate} st={st} proposedLo={lo} proposedHi={hi} />
            <div className="grid4">
              <Stat k="Allowed band" v={`[${mandate.bandLower}, ${mandate.bandUpper}]`} />
              <Stat k="Width" v={`${mandate.minWidth}–${mandate.maxWidth} ticks`} />
              <Stat k="Epoch turnover" v={`${st.epochRebalances}/${mandate.maxRebalancesPerEpoch} moves · ${st.epochShift}/${mandate.maxShiftPerEpoch} ticks`} />
              <Stat k="Exit window" v={`${mandate.exitWindow / 60} min`} />
              <Stat k="Max drawdown" v={`${mandate.maxDrawdownBps / 100}%`} />
              <Stat k="Oracle guard" v={`|spot−EMA| ≤ ${mandate.maxOracleDeviation}`} />
              <Stat k="Rebalances / violations" v={`${st.totalRebalances} / ${st.totalViolations}`} />
              <Stat k="Vault TVL" v={`${fmt(st.idle0)} idle0 · ${fmt(st.idle1)} idle1 · L=${fmt(st.positionLiquidity, 18, 1)}`} />
            </div>
          </section>

          <div className="cols">
            <section className="card">
              <h2>Curator console</h2>
              <p className="muted">The curator never touches funds. It signs an EIP-712 intent; any keeper relays it; the hook enforces the mandate.</p>
              <div className="row">
                <label>tickLower <input type="number" step={60} value={lo} onChange={(e) => setLo(Number(e.target.value))} /></label>
                <label>tickUpper <input type="number" step={60} value={hi} onChange={(e) => setHi(Number(e.target.value))} /></label>
                <button onClick={() => { const c = align(st.spotTick, 60); setLo(c - 900); setHi(c + 900); }}>Centre on spot</button>
              </div>
              <p>Pre-flight: <b className={preflight ? "bad" : "good"}>{VIOLATIONS[preflight]}</b>{deviation > mandate.maxOracleDeviation && <b className="bad"> · market unstable (will revert)</b>}</p>
              <button disabled={busy || !signer} onClick={() => submitIntent(lo, hi, "Rebalance", curatorSigner())}>Sign as curator & relay</button>
            </section>

            <section className="card red">
              <h2>Red team: stolen curator key</h2>
              <p className="muted">These are signed with the <b>real</b> curator key, so the signatures are valid. The mandate still blocks them, and every attempt is a strike.</p>
              <div className="stack">
                <button disabled={busy || !signer} onClick={() => submitIntent(mandate.bandLower - 6000, mandate.bandLower - 3000, "Dump range below band", curatorSigner())}>Park liquidity far out of band</button>
                <button disabled={busy || !signer} onClick={() => { const c = align(st.spotTick, 60); submitIntent(c - 60, c + 60, "Ultra-narrow range", curatorSigner()); }}>Ultra-narrow range (too thin)</button>
                <button disabled={busy || !signer} onClick={() => submitIntent(mandate.bandLower, mandate.bandUpper, "Max-width", curatorSigner())}>Whole band in one move (too wide)</button>
                <button disabled={busy || !signer} onClick={() => { const c = align(st.spotTick, 60) + 2400; submitIntent(c - 900, c + 900, "Big jump", curatorSigner()); }}>Jump the centre (turnover budget)</button>
                {chainId === 31337 && (
                  <button disabled={busy || !signer} onClick={() => submitIntent(st.tickLower - 60, st.tickUpper - 60, "Forged signature", localSigner(chainId, "Random attacker (anvil #2)"))}>Forge with a random key (reverts, no strike)</button>
                )}
              </div>
            </section>
          </div>

          <div className="cols">
            <section className="card">
              <h2>LP vault</h2>
              <p className="muted">Shares: {fmt(bals.shares, 18, 2)} · token0 {fmt(bals.t0)} · token1 {fmt(bals.t1)}</p>
              <div className="row">
                <button disabled={busy || !signer} onClick={() => send("Mint test tokens", async () => {
                  await signer!.wallet.writeContract({ address: dep.weth, abi: erc20Abi as never, functionName: "mint", args: [signer!.address, parseEther("10")], account: signer!.local ?? signer!.address, chain: signer!.wallet.chain } as never);
                  return write(dep.usdc, erc20Abi, "mint", [signer!.address, parseEther("30000")])();
                })}>Mint 10 mWETH + 30k mUSDC</button>
                <button disabled={busy || !signer} onClick={() => send("Approve", async () => {
                  await write(dep.token0, erc20Abi, "approve", [dep.hook, maxUint256])();
                  return write(dep.token1, erc20Abi, "approve", [dep.hook, maxUint256])();
                })}>Approve vault</button>
              </div>
              <div className="row">
                <label>max mWETH <input value={dep0} onChange={(e) => setDep0(e.target.value)} /></label>
                <label>max mUSDC <input value={dep1} onChange={(e) => setDep1(e.target.value)} /></label>
                <button disabled={busy || !signer || !!frozen} onClick={() => {
                  const [a0, a1] = wethIs0 ? [dep0, dep1] : [dep1, dep0];
                  send("Deposit", write(dep.hook, hookAbi, "deposit", [parseEther(a0), parseEther(a1), 0n, signer!.address]));
                }}>Deposit</button>
              </div>
              <button disabled={busy || !signer || bals.shares === 0n} onClick={() => send("Withdraw all", write(dep.hook, hookAbi, "withdraw", [bals.shares, 0n, 0n, signer!.address]))}>
                Withdraw all (works even when frozen)
              </button>
            </section>

            <section className="card">
              <h2>Governance & breakers</h2>
              {st.hasPendingMandate && pending ? (
                <div className="pending">
                  <b>Looser mandate queued</b>: band [{pending.bandLower}, {pending.bandUpper}], maxWidth {pending.maxWidth}.
                  <div className="countdown">{Math.max(0, Number(st.pendingMandateEta) - now)}s until it can execute. LPs who disagree can exit now.</div>
                  <button disabled={busy || !signer || Number(st.pendingMandateEta) > now} onClick={() => send("Execute mandate", write(dep.hook, hookAbi, "executeMandate", []))}>Execute (anyone, after ETA)</button>
                </div>
              ) : <p className="muted">No pending change. Tightening applies instantly; loosening waits out the exit window.</p>}
              <div className="stack">
                <button disabled={busy || !signer} onClick={() => send("Propose looser mandate", write(dep.hook, hookAbi, "proposeMandate", [{ ...mandate, bandLower: mandate.bandLower - 6000, bandUpper: mandate.bandUpper + 6000 }]))}>Owner: propose LOOSER band (timelocked)</button>
                <button disabled={busy || !signer} onClick={() => send("Propose tighter mandate", write(dep.hook, hookAbi, "proposeMandate", [{ ...mandate, maxRebalancesPerEpoch: Math.max(1, mandate.maxRebalancesPerEpoch - 1) }]))}>Owner: tighten turnover (instant)</button>
                <button disabled={busy || !signer} onClick={() => send("Checkpoint", write(dep.hook, hookAbi, "checkpoint", []))}>Run drawdown checkpoint (anyone)</button>
                <button disabled={busy || !signer} onClick={() => send("Reset breaker", write(dep.hook, hookAbi, "resetBreaker", []))}>Owner: reset breaker</button>
                {chainId === 31337 && <button onClick={() => timeTravel(600)}>Anvil: +10 minutes</button>}
              </div>
            </section>
          </div>

          <div className="cols">
            <section className="card">
              <h2>On-chain event feed</h2>
              <ul className="feed">
                {events.map((e, i) => (
                  <li key={i} className={e.name === "MandateViolation" || e.name === "CuratorQuarantined" || e.name === "BreakerTripped" ? "bad" : ""}>
                    <b>{e.name}</b> <span className="muted">#{String(e.block)}</span>{" "}
                    {e.name === "MandateViolation" && <>reason {VIOLATIONS[Number(e.args.reason)]} [{String(e.args.tickLower)}, {String(e.args.tickUpper)}]</>}
                    {e.name === "Rebalanced" && <>[{String(e.args.oldLower)}, {String(e.args.oldUpper)}] → [{String(e.args.newLower)}, {String(e.args.newUpper)}]</>}
                    {e.name === "BreakerTripped" && <>{FREEZE[Number(e.args.reason)]}</>}
                  </li>
                ))}
              </ul>
            </section>
            <section className="card">
              <h2>Session log</h2>
              <ul className="feed mono">{log.map((l, i) => <li key={i}>{l}</li>)}</ul>
            </section>
          </div>
          <footer className="muted">Hook {dep.hook} · Lens {dep.lens} · Pool {dep.poolId.slice(0, 10)}…</footer>
        </>
      )}
    </main>
  );
}

function Stat({ k, v, warn }: { k: string; v: string; warn?: boolean }) {
  return <div className={`stat ${warn ? "warn" : ""}`}><div className="k">{k}</div><div className="v">{v}</div></div>;
}
