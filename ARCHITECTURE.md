# Mandate Hook: Architecture

> An investment policy statement that a curator's key physically cannot break.
> UHI11 theme: **Active Management & Curation**. White space: *bounded curator permissions* + *signed-intent rebalancing*.

## 1. Problem

Curated liquidity (Arrakis, Gamma, Charm, Bunni-style ALMs, "vault" hooks) asks LPs to trust one hot key that can
move 100% of the capital to any range at any time. A stolen or rogue curator key can:

1. Park the whole position far out of range at a manipulated price and drain value into a counter-trade (the
   classic "rebalance into my own sandwich").
2. Churn the position every block, paying away value to arbitrageurs and MEV.
3. Quietly change the rules (strategy, fees, curator) with no notice to LPs.
4. Keep "managing" through a crash because nothing forces it to stop.

Today the answer is an off-chain promise ("our strategy only ever does X"). Mandate Hook turns the promise into
code that runs inside the Uniswap v4 pool.

## 2. Mechanism in one paragraph

The hook *is* the vault for exactly one v4 pool. LPs deposit both tokens and receive ERC-20 shares; all pool
liquidity is owned by the hook (external `modifyLiquidity` calls are rejected, so the pool is 100% curated). The
curator never touches funds. It can only sign **EIP-712 rebalance intents** (`tickLower, tickUpper, nonce, deadline`)
that anyone may relay. Every intent is checked against an on-chain **Mandate**: an allowed tick band, min/max range
width, a per-epoch turnover budget (rebalance count + total centre shift), and an oracle-deviation guard against a
manipulated spot price. A validly signed but off-mandate intent does **not** execute; it is recorded as an on-chain
**strike**. Once strikes reach `maxStrikes` the curator key is **quarantined** automatically: the "stolen key detector".
A **drawdown circuit breaker** (NAV/share against its high-water mark, priced at the hook's own EMA tick) and
**sentinels** (a Reactive Network watchdog) freeze active management, while **withdrawals always stay open**.
Governance changes are asymmetric: *tightening* applies immediately, while *loosening* the mandate or installing a new
curator waits out an **exit window** that LPs can see counting down in the UI.

## 3. Components

| Component | Where | Role |
|---|---|---|
| `MandateHook.sol` | Unichain Sepolia / anvil | v4 hook + single-pool vault (ERC-20 shares), mandate engine, breaker, governance timelock, EMA oracle |
| `MandateLib.sol` | library | Pure mandate checks (`check`, `isTighter`, `validate`), reused by tests and frontend simulation |
| `MandateSentinelReactive.sol` | Reactive Lasna | Reactive contract: subscribes to `PoolManager.Swap` for the pool (optionally on another chain), detects price shocks over a block window, and requests a callback. Optional CRON heartbeat |
| `MandateSentinelCallback.sol` | Unichain Sepolia | Reactive callback contract (`AbstractCallback`): authenticates the proxy + RSC, calls `hook.sentinelTrip()` / `hook.checkpoint()` |
| `script/*` | Foundry | Mine hook address (HookMiner + CREATE2), deploy, create pool, seed, run the red-team demo |
| `frontend/` | Next.js + wagmi/viem | Judge console: vault, mandate visualiser, curator signer, red-team panel, governance countdown, event feed |

```mermaid
flowchart LR
  LP[LPs] -- deposit / withdraw (always) --> H
  C[Curator key<br/>signs EIP-712 intents] -. signature .-> K[Keeper / anyone]
  K -- executeIntent --> H
  subgraph Pool["Uniswap v4 PoolManager (singleton)"]
    P[(ETH/USDC pool<br/>hook-owned liquidity only)]
  end
  H[MandateHook<br/>vault + mandate engine] <-- unlock / modifyLiquidity / take / settle --> P
  T[Traders] -- swap --> P
  P -- afterSwap --> H
  P -- Swap event --> R[MandateSentinelReactive<br/>Reactive Lasna]
  R -- callback via proxy --> CB[MandateSentinelCallback]
  CB -- sentinelTrip / checkpoint --> H
  G[Owner / LP council] -- tighten now, loosen after exit window --> H
```

## 4. Hook permissions

| Flag | Used | Why |
|---|---|---|
| `beforeInitialize` | yes | Bind exactly one pool; only `owner` may initialise; no native currency |
| `afterInitialize` | yes | Seed the EMA oracle with the initial tick |
| `beforeAddLiquidity` | yes | Revert `ExternalLiquidityNotAllowed`. v4 skips the hook when the hook itself is the caller, so only the vault can provide liquidity |
| `beforeRemoveLiquidity` | yes | Same, for symmetry and future-proofing |
| `afterSwap` | yes | Fold the previous tick into a time-weighted EMA (`referenceTick`) |
| everything else | no | No fee override, no return deltas, which keeps swap gas low and the attack surface small |

Address flags are mined with `HookMiner` against the canonical CREATE2 deployer `0x4e59b448…956C`.

## 5. State and roles

```text
Mandate {
  int24  bandLower, bandUpper     // allowed tick band for the whole position
  int24  minWidth, maxWidth       // range width bounds (ticks)
  uint32 epochLength              // turnover accounting epoch (s)
  uint16 maxRebalancesPerEpoch
  uint24 maxShiftPerEpoch         // sum of |centre move| per epoch (ticks)
  uint24 maxOracleDeviation       // |spot - EMA| allowed at execution (ticks)
  uint16 maxDrawdownBps           // NAV/share drawdown vs HWM that trips the breaker
  uint16 maxStrikes               // off-mandate signed intents before quarantine
  uint32 exitWindow               // notice period for loosening changes (s)
}
```

| Role | Can | Cannot |
|---|---|---|
| LP | deposit (when not frozen), **withdraw anytime** | — |
| Curator | sign rebalance intents inside the mandate | withdraw, move funds outside the band, exceed the turnover budget, change rules |
| Keeper (anyone) | relay a signed intent, call `checkpoint`, `executeMandate`/`acceptCurator` after the ETA | forge intents |
| Sentinel (Reactive callback) | freeze curator for `sentinelCooldown` | move funds, unfreeze |
| Owner (multisig/LP council) | tighten the mandate instantly, revoke the curator instantly, queue loosening/curator changes, reset the breaker, manage sentinels | bypass the exit window, touch LP funds |

## 6. Flows

### 6.1 Signed rebalance

```mermaid
sequenceDiagram
  participant Cur as Curator (signs off-chain)
  participant K as Keeper
  participant H as MandateHook
  participant PM as PoolManager
  Cur->>K: EIP-712 RebalanceIntent{lo,hi,nonce,deadline} + sig
  K->>H: executeIntent(intent, sig)
  H->>H: verify sig (ECDSA / ERC-1271), nonce, deadline<br/>not frozen / quarantined
  H->>H: |spot - EMA| <= maxOracleDeviation else revert MarketUnstable
  H->>H: MandateLib.check(): spacing, band, width, epoch count, epoch shift
  alt off-mandate
    H-->>K: returns (false, reason); strike++ ; emit MandateViolation
    H->>H: strikes >= maxStrikes => quarantine curator
  else on-mandate
    H->>PM: unlock()
    PM->>H: unlockCallback
    H->>PM: modifyLiquidity(old, -L) (principal + fees)
    H->>PM: modifyLiquidity(new, +L') sized from all vault tokens
    H->>PM: take / settle net deltas
    H->>H: epoch counters, checkpoint() drawdown, emit Rebalanced
  end
```

### 6.2 Deposit / withdraw
* Inside one `unlock`: (1) poke the position with `liquidityDelta = 0` so accrued fees land in `idle` *before*
  pricing shares (no fee-sniping); (2) shares = `min(max0·S/T0, max1·S/T1)` with `T` = position amounts at spot
  plus idle; (3) add `L·shares/S` liquidity paid by the LP and pull the matching idle slice; (4) mint shares.
* Withdraw mirrors this: poke, burn, remove `L·shares/S`, send the liquidity plus the idle slice. **No freeze can block it.**
* The first deposit locks `MIN_SHARES = 1000` to a dead address (inflation-attack guard). Idle balances are tracked in
  storage, never via `balanceOf` (donation-proof).

### 6.3 Governance (asymmetric timelock)
```mermaid
stateDiagram-v2
  [*] --> Active
  Active --> Active: proposeMandate(tighter) applies instantly
  Active --> Pending: proposeMandate(looser) / proposeCurator
  Pending --> Pending: LPs see countdown and may exit
  Pending --> Active: executeMandate / acceptCurator after ETA (anyone)
  Pending --> Active: cancel (owner)
```

### 6.4 Breaker
* **Strikes → quarantine** (curator-key compromise detector). Cleared only by installing a curator through the timelock, or immediately by revoking (`curator = 0` = passive mode).
* **Drawdown**: `checkpoint()` (permissionless; also run after every rebalance and by the Reactive heartbeat) computes
  NAV/share in the quote token (`Config.quoteIsToken0`, e.g. USDC) at the **EMA** price. Below `HWM·(1 - maxDrawdownBps)` → `drawdownTripped`. Owner reset only.
* **Sentinel freeze**: the Reactive watchdog sees a price shock (|Δtick| ≥ threshold within N blocks) on the pool, or on a
  reference pool on another chain, and freezes the curator for `sentinelCooldown`.

## 7. Sponsor integrations (only where essential)

| Sponsor | Integration | Essential because | Files |
|---|---|---|---|
| **Reactive Network** | RSC on Lasna subscribes to v4 `PoolManager.Swap(poolId)`, runs the shock detector, and calls back through the Unichain Sepolia callback proxy `0x775c9B99…66C1` into `MandateSentinelCallback`. Optional CRON heartbeat → `checkpoint()` | The watchdog must not depend on the curator (who may be compromised) or on an off-chain keeper; event-driven, can watch a *different chain's* reference market | `src/reactive/*`, `test/Reactive*.t.sol` |
| Circle (USDC) | Unichain Sepolia pool uses a MockUSDC-style 6-dec token on anvil. Real testnet USDC can be configured but **is not claimed** as an integration | — | — |
| EigenLayer / Fhenix / Ink / Across | **Not integrated**: not essential to the mechanism; adding them would be cosmetic | — | — |

Reactive API used: `reactive-lib-omni` (`AbstractReactive`, `SYSTEM = 0x8888…8888`, `requestCallbackV_1_0`,
`AbstractCallback(callbackProxy, rsc)` with `onlyServiceProvider` + `onlyCallbackSender`).

## 8. Threat model (security-researcher view)

| # | Threat | Mitigation | Test |
|---|---|---|---|
| T1 | Stolen curator key moves liquidity out of band / to a dump range | Band + width check; strike; quarantine | `test_redteam_*` |
| T2 | Stolen key churns position (MEV leak) | Per-epoch count + shift budget | fuzz `testFuzz_turnoverBudget` |
| T3 | Keeper times a valid intent into a manipulated price | `|spot - EMA| ≤ maxOracleDeviation`, EMA ignores same-block moves | `test_oracleDeviationBlocks` |
| T4 | Signature replay / cross-chain replay | nonce consumed even on violation; EIP-712 domain has chainId + verifying contract | `test_replay*` |
| T5 | Griefing strikes with junk sigs | Invalid signatures revert without a strike; only the curator key can strike itself | `test_invalidSigNoStrike` |
| T6 | Owner rug via loosened mandate / new curator | Loosening timelocked by the *current* exitWindow (≥ `MIN_EXIT_WINDOW`); withdrawals never blocked | `test_loosenTimelocked` |
| T7 | Fee sniping on deposit | Poke fees into idle before pricing shares | `test_noFeeSniping` |
| T8 | First-depositor inflation / donation | Dead shares + storage-tracked idle | `test_inflation*` |
| T9 | External LP dilutes accounting | `beforeAddLiquidity` reverts for anyone but the hook | `test_externalLiquidityBlocked` |
| T10 | Forged Reactive callback | `onlyServiceProvider` (proxy) + `onlyCallbackSender(rsc)` + hook `onlySentinel` | `test_callbackAuth*` |
| T11 | Malicious sentinel freezes forever | Freeze is time-boxed (`sentinelCooldown`), owner can remove sentinel; withdrawals stay open | `test_sentinelCooldown` |
| T12 | Withdrawal lock by breaker | Withdraw path has no breaker checks (invariant) | `invariant_withdrawAlwaysWorks` |

Known limitations (documented honestly): the EMA is a linear time-weighted approximation, not a manipulation-proof
oracle; the drawdown is measured in the quote-token numeraire (so it also trips on market crashes, which is intended policy);
single pool per hook; ERC-20 only (no native ETH); the curator cannot swap to rebalance inventory (idle remainder sits
until the next rebalance); unaudited.

## 9. Test plan

* **Unit** (real `PoolManager`, `PositionManager`, router via hookmate artifacts): permissions, binding, deposit/withdraw
  math, rebalance, each violation code, quarantine, epoch roll, governance timelock, tighter-vs-looser classification, breaker.
* **Fuzz**: deposit→withdraw round trip never profits (`≤ in`), turnover budget never exceeded, random intents never
  leave the band, `isTighter` monotonicity.
* **Invariant** (handler with deposits, withdraws, swaps, intents, warps): position ⊂ band; `withdraw` of all shares always
  succeeds; total shares > 0 ⇒ position liquidity is owned only by the hook; strikes ≤ maxStrikes.
* **Reactive**: RSC `react()` with a mocked system contract at `0x8888…`; the callback contract via the pranked proxy; the
  end-to-end shock → freeze path.
* **Scripted anvil demo**: deploy → seed → swaps → good rebalance → red-team (stolen key) → quarantine → loosen
  attempt timelocked → crash → drawdown breaker → LP exits.

## 10. Frontend plan

Next.js (App Router) + wagmi v2 + viem, deployments read from `frontend/src/deployments.json`.
1. **Pool and Mandate** visualiser: band, current range, spot vs EMA tick, epoch turnover meters.
2. **Vault**: deposit/withdraw, share price, NAV, HWM, breaker status.
3. **Curator console**: build and sign an EIP-712 intent in the wallet; the pre-flight mandate check runs client-side and mirrors `MandateLib`.
4. **Red team**: one-click "stolen key" attacks (out of band, too wide, churn, replay) simulated with `eth_call`, then broadcast to show the strike/quarantine live.
5. **Governance**: pending mandate diff + countdown, execute/cancel.
6. **Event feed**: Rebalanced / MandateViolation / CuratorQuarantined / BreakerTripped.

## 11. Demo script (≤5 min)

1. 0:00 Problem: one hot key controls 100% of curated LP capital.
2. 0:40 Mandate on screen: band, width, turnover, drawdown, exit window.
3. 1:20 Curator signs a valid intent; keeper relays; range moves.
4. 2:00 **Red team**: the "stolen key" signs an out-of-band dump range → strike; a churn attempt → strike → **quarantined**.
5. 2:50 Owner tries to loosen the mandate → countdown; LP withdraws during the window.
6. 3:30 Reactive watchdog: a price shock on the pool → callback → curator frozen; withdrawals still work.
7. 4:15 Tests, invariants, deployed addresses, limitations.
