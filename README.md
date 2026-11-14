# Mandate Hook

> **An investment policy that a curator's key physically cannot break.**
> A Uniswap v4 hook that turns a curated-liquidity vault's mandate (allowed tick band, range width, turnover budget,
> drawdown limit, notice period) into code that runs inside the pool. Validly signed off-mandate moves become on-chain
> **strikes**, enough strikes **quarantine** the curator key, and **LPs can always exit**.

UHI11 (Uniswap Hook Incubator) · theme: **Active Management & Curation** · white space: *bounded curator permissions* + *signed-intent rebalancing*

![console](docs/console-anvil.png)

**Live demo:** [https://mandate-hook.vercel.app](https://mandate-hook.vercel.app) — public production console, defaulting to Unichain Sepolia.

**Status:** unaudited hookathon MVP. 104 Foundry tests passing (unit, fuzz, invariant, Reactive e2e). Live on
**Unichain Sepolia** against the canonical Uniswap v4 PoolManager, with a Reactive Lasna watchdog that already
delivered a real callback. Addresses and every test transaction: [Testnet deployment](#testnet-deployment).
A human-voice narration script for the (max 5 minute) video is in [docs/VIDEO_SCRIPT.md](docs/VIDEO_SCRIPT.md).
The earlier AI-narrated demo is kept only as a local reference and is **not** for submission
([docs/JUDGE_WALKTHROUGH.md](docs/JUDGE_WALKTHROUGH.md)).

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
| `docs/anvil-demo.log`, `docs/unichain-sepolia-fork-demo.log` | Captured local / fork demo runs |
| `docs/VIDEO_SCRIPT.md` | Human-voice narration script (under 5 minutes) for the judges' video |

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

## Testnet deployment

Live on **Unichain Sepolia** (chain 1301). Explorer: [sepolia.uniscan.xyz](https://sepolia.uniscan.xyz). Verified source also on [Blockscout](https://unichain-sepolia.blockscout.com/) and [Sourcify](https://sourcify.dev/).

The stack talks to the official Uniswap v4 contracts (PoolManager `0x00B036B58a818B1BC34d502D3fE730Db729e62AC`, PositionManager `0xf969Aee60879C54bAAed9F3eD26147Db216Fd664`, Hookmate V4 router `0x9cD2b0a732dd5e023a5539921e0FD1c30E198Dba`) and the official Reactive callback proxy `0x775c9B990ADe401060B78D0e98684eEf8d2466C1`.

### Contracts

| Contract | Network | Address |
|---|---|---|
| MandateHook (CREATE2) | Unichain Sepolia | [`0x9054db4444555AA01155dCEb540728791F8c3A40`](https://sepolia.uniscan.xyz/address/0x9054db4444555AA01155dCEb540728791F8c3A40) ([verified](https://unichain-sepolia.blockscout.com/address/0x9054db4444555AA01155dCEb540728791F8c3A40?tab=contract)) |
| MandateLens | Unichain Sepolia | [`0xbAd19055CACcf848F208d199427fa65428a10f36`](https://sepolia.uniscan.xyz/address/0xbAd19055CACcf848F208d199427fa65428a10f36) ([verified](https://unichain-sepolia.blockscout.com/address/0xbAd19055CACcf848F208d199427fa65428a10f36?tab=contract)) |
| MandateSentinelCallback | Unichain Sepolia | [`0x9F1Be8359C6aC39669DAC7261342CaC01AC87064`](https://sepolia.uniscan.xyz/address/0x9F1Be8359C6aC39669DAC7261342CaC01AC87064) ([verified](https://unichain-sepolia.blockscout.com/address/0x9F1Be8359C6aC39669DAC7261342CaC01AC87064?tab=contract)) |
| mUSDC (mock, token0) | Unichain Sepolia | [`0x2CEFEA022CBb340Ecec2Cc91981bC40c26f68E18`](https://sepolia.uniscan.xyz/address/0x2CEFEA022CBb340Ecec2Cc91981bC40c26f68E18) |
| mWETH (mock, token1) | Unichain Sepolia | [`0x9bC1cF12174b6907b736707878686fA39E28e8Da`](https://sepolia.uniscan.xyz/address/0x9bC1cF12174b6907b736707878686fA39E28e8Da) |
| MandateSentinelReactive (RSC) | Reactive Lasna (5318007) | [`0x9bC1cF12174b6907b736707878686fA39E28e8Da`](https://lasna-omni.reactscan.net/address/0x9bC1cF12174b6907b736707878686fA39E28e8Da) ([Sourcify](https://repo.sourcify.dev/5318007/0x9bC1cF12174b6907b736707878686fA39E28e8Da)) |
| v4 PoolManager (canonical) | Unichain Sepolia | [`0x00B036B58a818B1BC34d502D3fE730Db729e62AC`](https://sepolia.uniscan.xyz/address/0x00B036B58a818B1BC34d502D3fE730Db729e62AC) |
| Reactive callback proxy (canonical) | Unichain Sepolia | [`0x775c9B990ADe401060B78D0e98684eEf8d2466C1`](https://sepolia.uniscan.xyz/address/0x775c9B990ADe401060B78D0e98684eEf8d2466C1) |

- **PoolId:** `0x6c173536d719d2323ef4a8723b2abe381799d02d9da3723a4134a6f85c6278bb`
- **Fee / spacing:** 0.30% / 60
- **Owner & curator (demo key):** `0xFdD615fBF1C63E7AaC3dEf820417C86Df34B689f`
- **Note:** the RSC on Lasna and the mock mWETH on Unichain Sepolia share the same address because both were the first `CREATE` from that wallet on their chain. They are different contracts on different networks.

### Test transactions

Every action below is a real Unichain Sepolia (or Lasna / Base Sepolia faucet) transaction.

| Purpose | Tx |
|---|---|
| Deploy mock mWETH | [0x88cc0698…](https://sepolia.uniscan.xyz/tx/0x88cc0698826710bea50dd8fcc797046db69f4d6bf103024be24c1c9bb864253f) |
| Deploy mock mUSDC | [0xeacf331f…](https://sepolia.uniscan.xyz/tx/0xeacf331f916745440c4c10dd8ff6b6eaf9ef44db094cafe6f010cb937a35a6be) |
| Mint mWETH to deployer | [0x85e32f1d…](https://sepolia.uniscan.xyz/tx/0x85e32f1d9c68294f06a17294be120199871218f0e4a373e5513cbb881b2426f0) |
| Mint mUSDC to deployer | [0xc17f5acb…](https://sepolia.uniscan.xyz/tx/0xc17f5acbeefb0b623f5da80434748111ea67da494fbf6910e8f89a3b27b19f58) |
| Deploy MandateHook (CREATE2) | [0xfe145c76…](https://sepolia.uniscan.xyz/tx/0xfe145c76bb8151791aea35e377282c102d974216fe8c2b60fdf6701fc4578a72) |
| Initialise the v4 pool | [0x6bce438e…](https://sepolia.uniscan.xyz/tx/0x6bce438ec05cadcfec730a1f098bf66b25586990a8fb0159eef5bcf2f99b7a1b) |
| Set the initial tick range | [0x41de687b…](https://sepolia.uniscan.xyz/tx/0x41de687b724c6424b289e16db4e67c9311e30fac739d4d9b4789f1bb429a231a) |
| Approve hook to spend mWETH | [0xb4947af4…](https://sepolia.uniscan.xyz/tx/0xb4947af43a6b06aa6585f3a5e21ba058dcbe5cee85aa67a275d6e1164fbb5375) |
| Approve hook to spend mUSDC | [0x645c624e…](https://sepolia.uniscan.xyz/tx/0x645c624e48016308cc15043f8bdcac0a2eed09c08f1cb345b2afee767fb359e6) |
| Seed the vault (first deposit) | [0xea8eab6b…](https://sepolia.uniscan.xyz/tx/0xea8eab6b03bf1f05abbd16c4704d688d3d41e94a400b85b86490e439cda42623) |
| Approve router to spend mWETH | [0x7661d2f7…](https://sepolia.uniscan.xyz/tx/0x7661d2f7aa8bcdc9c3aa2fbba8c5a2ef8be9eba3f4266724f2460745c227faaf) |
| Approve router to spend mUSDC | [0x5814050a…](https://sepolia.uniscan.xyz/tx/0x5814050af8d76184973c1fb55f993803dadc85fc58ebc381b1e974478ec321e1) |
| Deploy MandateLens | [0xedd4f345…](https://sepolia.uniscan.xyz/tx/0xedd4f3452213db80d6a5146962a83d83b587a0fbdb044ab95e80d9fb77845a7e) |
| Request lREACT from the Base Sepolia faucet (0.02 ETH → 2 lREACT) | [0x15646c66…](https://sepolia.basescan.org/tx/0x15646c6678771eb560eaed917d87433802fd712dd914bb0ddc5e3c19c59c06cf) |
| Deploy MandateSentinelReactive on Lasna | [0x6a2eaa9e…](https://lasna-omni.reactscan.net/tx/0x6a2eaa9e55412b5b55ff37e9aafec48cb6c299651f8ba0423d85c0fb1abd9e2c) |
| Deploy MandateSentinelCallback (funded with 0.003 ETH) | [0xe80fff3b…](https://sepolia.uniscan.xyz/tx/0xe80fff3b9c8462822bcc369644ac38e06079a7ed6f73022a511132fc34569f58) |
| Register the callback as a hook sentinel | [0x687bdff6…](https://sepolia.uniscan.xyz/tx/0x687bdff6edd095c3f2fc7f2bd2c0b7cc91aeba1bd90f4b16df7629e71dd4004a) |
| Wire RSC `setRecipient` to the callback (Lasna) | [0x20d8d141…](https://lasna-omni.reactscan.net/tx/0x20d8d141d1b04e542a4670ba1dba7d146ec193407873ec471a241548dd793609) |
| Extra LP deposit (6k mUSDC + 2 mWETH) | [0xe1f54705…](https://sepolia.uniscan.xyz/tx/0xe1f547056ef75ffc7bb6df9cb677f2db0711086bb17d5905714afd277b428847) |
| Swap 1 — sell 1 mWETH | [0x1f55221d…](https://sepolia.uniscan.xyz/tx/0x1f55221d065d8514ab516591ac2876285999e0349412b53348671398de631e2b) |
| Swap 2 — buy back with ~3k mUSDC | [0x48064b0b…](https://sepolia.uniscan.xyz/tx/0x48064b0b8fa4646337d33328d024d6a84c7125a49426192e5b0ba64b9e75f8f0) |
| Swap 3 — sell 1 mWETH | [0x22007dc7…](https://sepolia.uniscan.xyz/tx/0x22007dc789f208ca230816566cd01134017421f299ca3219a398031fb151dc29) |
| Swap 4 — buy back with ~3k mUSDC | [0x3a2a494c…](https://sepolia.uniscan.xyz/tx/0x3a2a494cfc8c9c8755dd4064635d2b342ea39ef38e12d91f56c169743012e398) |
| Swap 5 — sell 1 mWETH | [0xe5bceb2c…](https://sepolia.uniscan.xyz/tx/0xe5bceb2c3391a794ace2cf9e0fe1dcddff4a498ffb336ab7021ea85c1783607a) |
| Swap 6 — buy back with ~3k mUSDC | [0x101ae7ec…](https://sepolia.uniscan.xyz/tx/0x101ae7ec23037edb0e12d7efa24c0e4f601e8f137ff6cab3508704146aa3e70e) |
| Swap 7 — sell 1 mWETH | [0x44c00e9b…](https://sepolia.uniscan.xyz/tx/0x44c00e9b0365382f429b2cf29da3402a6a169b5177abe7a10262b3b53e61a3df) |
| Swap 8 — buy back with ~3k mUSDC | [0x96ba85dc…](https://sepolia.uniscan.xyz/tx/0x96ba85dc90ae894da812f371029b39f8d209f862132d5084f9805fedfc50c07d) |
| Curator-signed on-mandate rebalance (executed) | [0x760742f1…](https://sepolia.uniscan.xyz/tx/0x760742f1fe8c74305abe916b5dcde9f239cdd07a3a01fc525adf8068c0319bcc) |
| Red team: valid signature, out-of-band dump range → strike 1 (not executed) | [0x0434bab2…](https://sepolia.uniscan.xyz/tx/0x0434bab28dc8492776f42ac426deed3d32458ca1f35dab7b5b80606e7fe4246e) |
| Red team: ultra-narrow range → strike 2, curator quarantined | [0x5f23d3b6…](https://sepolia.uniscan.xyz/tx/0x5f23d3b64eca2da80d86c39ee6335c236fbcac25bd5d046ebad7c0845b857729) |
| Crash swap: sell 9 mWETH (~356 tick move, Reactive shock) | [0x914d44fd…](https://sepolia.uniscan.xyz/tx/0x914d44fd5e93121efe0897b68a99a9c0996ff0e1203675b813e37c2358577b8c) |
| Permissionless `checkpoint()` after the crash | [0xa6b00ef3…](https://sepolia.uniscan.xyz/tx/0xa6b00ef35cdf171431368226dc57d85110616a052dd12320fd417baecabbc63f) |
| Reactive callback: `onShock` via official proxy, sentinel freeze | [0xa27f7717…](https://sepolia.uniscan.xyz/tx/0xa27f7717b6afbc800eac0ce6974c005d535e3bfd36f4eed5ea31019b99fa9b62) |
| Owner queues a looser mandate (exit-window timelock) | [0xec02275c…](https://sepolia.uniscan.xyz/tx/0xec02275c04856df6d1c18249a7c880b0ac1e8ac34be99d48d0d018b05f5de07e) |
| LP withdraws half their shares while the breaker is on | [0x060925fb…](https://sepolia.uniscan.xyz/tx/0x060925fbb7275de1c6a5b201edb924e52f9b8115ecdf732eb984ab1ad751200a) |
| Frontend console: permissionless checkpoint (Playwright e2e) | [0x3bb977fe…](https://sepolia.uniscan.xyz/tx/0x3bb977fe6e18b5730c2956a0be90f9276e5a8d5048d7a7db2ce18ff66fae0737) |
| Live Vercel console: permissionless checkpoint (Playwright against production) | [0x2808e12b…](https://sepolia.uniscan.xyz/tx/0x2808e12bee41d270e42ea692a361856ac33ee95f62864f9f4eec1cfe11cfe11e) |

What the live state proved:

- Signed on-mandate rebalance executed; range moved to `[-81000, -79200]`.
- Two valid off-mandate intents became strikes and **quarantined** the curator key.
- The Lasna RSC saw the ~356-tick crash (`swapsSeen = 9`, `shocks = 1`) and the official callback proxy delivered `onShock` (`shocksReceived = 1`), freezing the curator (`BreakerTripped` reason Sentinel).
- An LP withdrew half their shares during the freeze. Exit worked.
- A looser mandate was queued and cannot execute until the one-hour exit window ends.
- The **drawdown breaker did not trip**: NAV per share dropped well under the 4% `maxDrawdownBps` threshold. The crash was used to drive the Reactive shock, not a 4% NAV decline.

Redeploy: `CHAIN=unichain KEY_FILE=/path/to/key ./script/deploy-testnet.sh` (reads the key from a file and never prints it). lREACT for the Lasna leg can be requested from the Base Sepolia faucet `0x2afaFD298b23b62760711756088F75B7409f5967` (1 ETH → 100 lREACT) or the Ethereum Sepolia faucet `0x9b9BB25f1A81078C544C829c5EB7822d747Cf434`.

### Live demo

Public production URL: **[https://mandate-hook.vercel.app](https://mandate-hook.vercel.app)**.

The console is wired to the Unichain Sepolia contracts in this section. Playwright headless confirmed the read path (quarantined curator, rebalanced range, pending looser mandate, Reactive shock/callback, Uniscan links) and one write from the live site: permissionless `checkpoint()` at [0x2808e12b…](https://sepolia.uniscan.xyz/tx/0x2808e12bee41d270e42ea692a361856ac33ee95f62864f9f4eec1cfe11cfe11e).

### Frontend (Vercel)

The judge console lives in `frontend/`. Anvil remains a dropdown option when `deployments/31337.json` is present; the default network is Unichain Sepolia.

| Setting | Value |
|---|---|
| Production URL | [https://mandate-hook.vercel.app](https://mandate-hook.vercel.app) |
| Vercel project | `mandate-hook` (team `nosakhares-projects`) |
| Git integration | private repo `Najnomics/mandate-hook`, production branch `main` |
| Root directory | `frontend` |
| Framework | Next.js |
| Build command | `npm run build` |
| Install command | `npm install` |
| Deployment Protection | Vercel Authentication on **preview only** (production is public) |

Environment variables (also in `frontend/.env.example`):

| Name | Value |
|---|---|
| `NEXT_PUBLIC_DEFAULT_CHAIN_ID` | `1301` |
| `NEXT_PUBLIC_RPC_1301` | `https://sepolia.unichain.org` |
| `NEXT_PUBLIC_RPC_5318007` | `https://lasna-rpc.rnk.dev/` |
| `NEXT_PUBLIC_EXPLORER_1301` | `https://sepolia.uniscan.xyz` |
| `NEXT_PUBLIC_ANVIL_RPC` | optional, local only |

Do not run `npm run sync` on Vercel — `frontend/src/deployments.json` and the ABIs are already committed. Local anvil still works with `./script/local-stack.sh` and `NEXT_PUBLIC_ANVIL_RPC`.

## Judging criteria mapping

| Criterion | Evidence |
|---|---|
| Original idea (30%) | Bounded curator permissions + strike/quarantine stolen-key detector + asymmetric timelock: listed by Atrium as unexplored white space |
| Unique execution (25%) | Hook-as-vault with external liquidity blocked; EIP-712 intents with 7702/1271 support; EMA oracle in `afterSwap`; Reactive cross-chain watchdog |
| Impact (20%) | Makes curated liquidity safe to delegate: LPs keep exit rights and notice periods, curators can prove they never overstepped |
| Functionality (15%) | 104 tests incl. invariants; live Unichain Sepolia + Reactive Lasna deployment with explorer txs; working console |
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
