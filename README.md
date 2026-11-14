# Mandate Hook

> **An investment policy that a curator's key physically cannot break.**
> A Uniswap v4 hook that turns a curated-liquidity vault's mandate (allowed tick band, range width, turnover budget,
> drawdown limit, notice period) into code that runs inside the pool. Validly signed off-mandate moves become on-chain
> **strikes**, enough strikes **quarantine** the curator key, and **LPs can always exit**.

UHI11 (Uniswap Hook Incubator) · theme: **Active Management & Curation** · white space: *bounded curator permissions* + *signed-intent rebalancing*

![console](docs/console-anvil.png)

**Status:** unaudited hookathon MVP. 104 Foundry tests passing (unit, fuzz, invariant, Reactive e2e). Every judge flow is
driven through the real UI in headless Chrome with on-chain checks ([docs/JUDGE_WALKTHROUGH.md](docs/JUDGE_WALKTHROUGH.md),
[demo video, 6 min](docs/demo/mandate-hook-demo.mp4), [zip](docs/demo/mandate-hook-demo.zip)). Full scripted
demo runs on a local anvil chain and on a **fork of Unichain Sepolia against the canonical v4 PoolManager**.
Live testnet addresses: see [Deployments](#deployments).

---

## The problem

Curated liquidity (ALM vaults, "vault hooks") asks LPs to trust one hot key that can move 100% of the capital to
any range at any time. A stolen or rogue curator key can:

1. Park the position far out of range at a manipulated price and trade against it ("rebalance into my own sandwich").
2. Churn the position every block and leak value to arbitrage and MEV.
3. Quietly change the strategy or the curator with no notice to LPs.
4. Keep "managing" through a crash.

Today the protection is an off-chain promise. Mandate Hook enforces it in the pool.

## How it works

| Layer | What the hook enforces |
|---|---|
| **Curated pool** | The hook *is* the vault for one pool (ERC-20 shares). `beforeAddLiquidity` / `beforeRemoveLiquidity` revert for everyone except the hook, so the pool holds only mandate-governed liquidity. |
| **Signed intents** | The curator never touches funds. It signs EIP-712 `RebalanceIntent{tickLower,tickUpper,nonce,deadline}` and anyone relays it. ECDSA (including EIP-7702-delegated EOAs) and ERC-1271 (Safe) curators are supported. |
| **Mandate** | Allowed band, min/max width, tick alignment, per-epoch turnover (moves + total centre shift). |
| **Strikes → quarantine** | A *validly signed* off-mandate intent doesn't execute. It records a strike (nonce consumed, `MandateViolation` event), and `maxStrikes` strikes quarantine the key. A thief probing with a stolen key gets caught. Junk signatures revert without a strike, so nobody can grief the curator. |
| **Oracle guard** | Intents only execute if `|spot − EMA| ≤ maxOracleDeviation`. The EMA is folded in `afterSwap` and ignores same-block moves, so a keeper can't time a valid intent into a manipulated price. Market instability reverts with **no** strike. |
| **Drawdown breaker** | `checkpoint()` (permissionless, also run after every rebalance and by the Reactive heartbeat) marks NAV/share at the EMA price. If it falls below `HWM × (1 − maxDrawdownBps)`, the curator is frozen. |
| **Reactive watchdog** | A Reactive Network contract watches `PoolManager.Swap` for the pool (or a reference pool on another chain) and freezes the curator on a price shock through an authenticated callback. |
| **Asymmetric governance** | Tightening the mandate or revoking the curator applies **instantly**. Loosening it or installing a new curator waits out the **exit window** (≥ a hard floor), with a countdown in the UI. |
| **Always-on exit** | `withdraw` has no breaker checks. The invariant suite proves it never fails. |

```mermaid
flowchart LR
  LP[LPs] -- deposit / withdraw (always) --> H
  C[Curator key] -. EIP-712 intent .-> K[Keeper / anyone]
  K -- executeIntent --> H[MandateHook<br/>vault + mandate engine]
  H <-- unlock · modifyLiquidity · take/settle --> PM[(v4 PoolManager)]
  T[Traders] -- swap --> PM -- afterSwap: EMA --> H
  PM -- Swap event --> R[MandateSentinelReactive<br/>Reactive Lasna]
  R -- callback proxy --> CB[MandateSentinelCallback] -- sentinelTrip / checkpoint --> H
  G[Owner / LP council] -- tighten now · loosen after exit window --> H
```

Full design, sequence and state diagrams, roles, and the threat model are in **[ARCHITECTURE.md](ARCHITECTURE.md)**.

## Why this is new

* Atrium's UHI11 brief lists *bounded curator permissions*, *signed-intent rebalancing* and *on-chain curator track
  record* as white space, with zero matches across 759 prior hooks. Mandate Hook ships all three in one mechanism.
* Past "auto-rebalancer" hooks (ALO, UniBrain and others) add *more* automation. Mandate Hook adds **accountability**:
  it bounds what automation (or a compromised key) may do, and it keeps a permanent on-chain record of every attempt to
  overstep.
* The strike/quarantine design treats key compromise as a first-class threat. Most vault designs model it as "out of scope".

## Repository map

| Path | What |
|---|---|
| `src/MandateHook.sol` | Hook + single-pool vault + mandate engine + breaker + timelocked governance |
| `src/libraries/MandateLib.sol` | Pure mandate checks (`validate`, `check`, `isTighter`, `centreShift`) |
| `src/MandateLens.sol` | Read aggregator (`getVaultState`, `previewIntent`), which keeps the hook under EIP-170 |
| `src/reactive/MandateSentinelReactive.sol` | Reactive contract (Lasna): Swap-event shock detector + optional CRON heartbeat |
| `src/reactive/MandateSentinelCallback.sol` | Destination callback (`AbstractCallback`): proxy + RSC authenticated |
| `test/` | `MandateHook.t.sol` (unit/red-team), `MandateHookFuzz.t.sol`, `MandateLib.t.sol`, `invariant/`, `Reactive.t.sol` |
| `script/DeployMandate.s.sol` | Mines the hook address (HookMiner + canonical CREATE2), deploys, initialises the pool, seeds the vault |
| `script/Demo.s.sol`, `script/demo-anvil.sh` | Scripted end-to-end judge demo |
| `script/DeployReactive.s.sol`, `script/deploy-testnet.sh` | Testnet + Reactive Lasna deployment |
| `frontend/` | Next.js 16 + viem judge console |
| `docs/anvil-demo.log`, `docs/unichain-sepolia-fork-demo.log` | Captured demo runs |

## Run it

```bash
git clone --recurse-submodules git@github.com:Najnomics/mandate-hook.git && cd mandate-hook
forge test                       # 104 tests
./script/demo-anvil.sh           # boots anvil on :8645, deploys, runs the full story
```

The demo script walks through: deploy → swaps → a curator-signed rebalance → **red team** (a stolen key tries an
out-of-band dump range, then an ultra-narrow range → 2 strikes → quarantined) → owner queues a looser mandate
(timelocked) → executes after the window → Reactive callback freezes the curator → LP withdraws while frozen →
market crash → drawdown breaker trips → LP exits again.

To test against the canonical Unichain Sepolia PoolManager without spending gas:
```bash
anvil --fork-url https://sepolia.unichain.org --port 8646 &
RPC=http://127.0.0.1:8646 ./script/demo-anvil.sh
```

### Full local stack + automated judge walkthrough

```bash
./script/local-stack.sh          # anvil :8645 → contracts → local Reactive emulation + relayer → console on :3011
cd frontend && node e2e/walkthrough.mjs   # drives every flow in headless Chrome, checks chain state, saves screenshots
cd .. && ./script/local-stack.sh stop     # stops only the processes it started (PIDs in .local-stack/)
```
On anvil the Reactive Network is emulated: `DeployLocalReactive.s.sol` etches a mock system contract at `0x8888…`
and deploys the real `MandateSentinelReactive` + `MandateSentinelCallback`; `frontend/scripts/reactive-relayer.mjs`
feeds PoolManager `Swap` logs into the RSC's `react()` and delivers its callbacks, exactly as the Reactive VM would.
Step-by-step script with expected results: [docs/JUDGE_WALKTHROUGH.md](docs/JUDGE_WALKTHROUGH.md).

### Frontend (judge console)

```bash
cd frontend && npm install && npm run sync     # copies ABIs + deployments/*.json
NEXT_PUBLIC_ANVIL_RPC=http://127.0.0.1:8645 npm run dev
```
On anvil, pick an account (owner/LP, curator, random attacker, fresh LP) or "Injected wallet". The anvil ones are public dev
keys, so no wallet is needed. On Sepolia, connect an injected wallet: wrong-network detection with a one-click switch,
inputs are validated (amount format, balance, allowance, shares), double submits are locked out, and the chosen wallet
survives a page refresh. Panels: live mandate/position visualiser (band, range, spot, EMA), curator
console with client-side pre-flight that mirrors `MandateLib`, one-click red-team attacks (simulated first, then
broadcast; the verdict is read from the receipt events), LP vault (mint test tokens, deposit, withdraw), trader (swaps
through the v4 router), Reactive watchdog panel, governance and curator-key timelocks, anvil time travel, on-chain event feed.

## Tests

```
test/MandateHook.t.sol        69  unit + red-team + governance + breakers (real PoolManager/PositionManager/router)
test/Reactive.t.sol           16  RSC subscriptions, shock detection, cron, callback auth, e2e swap→react→callback→freeze
test/MandateLib.t.sol          7  validation codes, isTighter on every dimension, fuzzed transitivity/band containment
test/MandateHookFuzz.t.sol     5  deposit→withdraw never profits, intents never leave the band, turnover budget, value conservation
test/invariant/                6  invariants over 64×50 random deposit/withdraw/swap/rebalance/warp sequences:
                                  position ⊂ band, pool liquidity == accounting, idle backed by balances,
                                  withdraw never fails, strikes ≤ max, dead shares locked
```

## Sponsor integrations

| Partner | Used for | Where |
|---|---|---|
| **Uniswap v4** | Hook permissions `beforeInitialize/afterInitialize/beforeAddLiquidity/beforeRemoveLiquidity/afterSwap`, flash-accounting vault via `unlock`/`modifyLiquidity`/`take`/`settle`, OpenZeppelin `BaseHook` + `CurrencySettler`, HookMiner | `src/MandateHook.sol` |
| **Reactive Network** | Event-driven, keeper-free watchdog: RSC on Lasna subscribes to `PoolManager.Swap(poolId)`, detects shocks within a block window, and calls back via the destination callback proxy (`reactive-lib-omni`: `AbstractReactive`, `requestCallbackV_1_0`, `AbstractCallback` with `onlyServiceProvider` + `onlyCallbackSender`). Optional CRON heartbeat → drawdown `checkpoint()` | `src/reactive/*`, `test/Reactive.t.sol` |

Other sponsors (EigenLayer, Fhenix, Circle, Ink, Across) were deliberately **not** integrated: none is essential to
the mechanism, and cosmetic integrations would dilute it.

## Deployments

| Network | Contract | Address |
|---|---|---|
| anvil / Unichain Sepolia fork | full stack | reproducible via the scripts above (`docs/*.log`) |
| Ethereum Sepolia | MandateHook / pool / RSC | _pending: deployer wallet not yet funded_ |

Canonical addresses used: PoolManager Unichain Sepolia `0x00B036B58a818B1BC34d502D3fE730Db729e62AC`, Ethereum Sepolia
`0xE03A1074c86CFeDd5C142C4F04F1a1536e203543`. Reactive callback proxy Unichain Sepolia
`0x775c9B990ADe401060B78D0e98684eEf8d2466C1`, Ethereum Sepolia `0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4`.

Deploy: `CHAIN=sepolia KEY_FILE=/path/to/key ./script/deploy-testnet.sh` (reads the key from a file and never prints it).

## Judging criteria mapping

| Criterion | Evidence |
|---|---|
| Original idea (30%) | Bounded curator permissions + strike/quarantine stolen-key detector + asymmetric timelock: listed by Atrium as unexplored white space |
| Unique execution (25%) | Hook-as-vault with external liquidity blocked; EIP-712 intents with 7702/1271 support; EMA oracle in `afterSwap`; Reactive cross-chain watchdog |
| Impact (20%) | Makes curated liquidity safe to delegate: LPs keep exit rights and notice periods, curators can prove they never overstepped |
| Functionality (15%) | 104 tests incl. invariants; scripted anvil and canonical-PoolManager fork demos; working console |
| Presentation (10%) | Red-team console, demo script in ARCHITECTURE.md §11 |

## Known limitations (honest)

* The EMA is a linear time-weighted approximation, not a manipulation-proof oracle. Sustained multi-block
  manipulation can move it, though the band still bounds what the curator can do.
* Drawdown is measured in the configured quote token (`Config.quoteIsToken0`, e.g. USDC) at the EMA price, so it
  also trips on market crashes. That is intended policy (stop active management in a crash).
* The curator cannot swap to rebalance inventory: leftovers sit idle until the next rebalance. One pool per hook,
  ERC-20 only.
* Because the pool only holds vault liquidity, prices outside the vault range have no liquidity (by design for a curated pool).
* The owner can reset the breaker immediately (documented trust assumption; use a multisig/LP council).
* Unaudited.

## License
MIT
