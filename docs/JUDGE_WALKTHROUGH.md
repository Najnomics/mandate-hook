# Mandate Hook: judge walkthrough

A step-by-step demo script for the real console, with the expected result of every action. The same script is
automated in [`frontend/e2e/walkthrough.mjs`](../frontend/e2e/walkthrough.mjs). It drives headless Chrome with an
injected EIP-1193 wallet (anvil account #5, the "MetaMask" user) plus the anvil dev accounts, and **after every UI
action it reads the chain with viem and asserts that the UI shows the same thing**.

**Last run:** 7 / 7 flows passed, 106 checks, 0 failures (`docs/judge-walkthrough/results.json`).
**Narrated video of this walkthrough (6:06):** [`docs/demo/mandate-hook-demo.mp4`](demo/mandate-hook-demo.mp4)
(also zipped as [`docs/demo/mandate-hook-demo.zip`](demo/mandate-hook-demo.zip)). It is one continuous live recording
of the real console with a visible cursor, typed inputs and live state updates. Each narration segment is aligned to
its slice of the recording, with at most 2x speed-up. `docs/demo/frame-check.py` samples a frame every 5 s and checks
that consecutive frames in the demo section differ: 56/56 pairs changed, minimum 0.42% of pixels, median 18%.

Rebuild the video: `./script/local-stack.sh`, then `python docs/demo/tts.py` (Kokoro TTS), then
`cd frontend && VIDEO=1 NARRATION=../docs/demo/build/segments.json node e2e/walkthrough.mjs`, then
`python docs/demo/make-video.py && python docs/demo/frame-check.py`.

## 0. Setup (about 1 minute)

```bash
forge test                                 # 104 tests green
./script/local-stack.sh                    # anvil :8645 → DeployMandate → DeployLocalReactive → relayer → console :3011
open http://127.0.0.1:3011                 # or: cd frontend && node e2e/walkthrough.mjs
./script/local-stack.sh stop               # afterwards; only kills PIDs it started
```

Accounts (wallet dropdown): **Owner / LP (#0)**, **Curator (#1)**, **Random attacker / new LP (#2)**, **Fresh LP, no
tokens (#4)**, **Injected wallet** (any EIP-1193 wallet on chain 31337).
Demo mandate: band = centre ± 6000 ticks, width 600–4800, 3 rebalances and 3000 ticks of centre shift per 1h epoch,
oracle deviation 300, max drawdown 4% (in mUSDC), 2 strikes → quarantine, exit window 1h, sentinel freeze 30 min.
The Reactive sentinel trips on a ≥ 300-tick move within 50 blocks.

---

## 1. Landing page and wrong-network guard
| # | Action | Expected |
|---|---|---|
| 1.1 | Open the console (no wallet) | Read-only dashboard (the status bar stays pinned while scrolling; every ✓/✗ result also pops up as a toast): price, spot/EMA tick, NAV vs HWM, strikes `0 / 2`, curator `active`, breaker `armed`, range, band. Matches `MandateLens.getVaultState`. |
| 1.2 | Wallet → **Injected wallet** (wallet on chain 1) | Red banner "Wallet is on chain 1, this deployment is on Anvil (31337)". Every action button is disabled. |
| 1.3 | **Switch network** | `wallet_switchEthereumChain` → banner disappears, header shows `0x9965…` · visitor. |

![](judge-walkthrough/01-landing-readonly.png) ![](judge-walkthrough/02-wrong-network.png)

## 2. LP deposit / withdraw (with the mistakes real users make)
| # | Action | Expected |
|---|---|---|
| 2.1 | Deposit 1 mWETH / 3000 mUSDC with no tokens | `Deposit: ✗ insufficient balance (have 0 mWETH / 0 mUSDC)`, no transaction. |
| 2.2 | Amount `abc`, `-1`, `0`, empty, 19 decimals | `not a valid number` / `must be greater than 0` / `enter an amount`, no transaction. |
| 2.3 | **Mint 10 mWETH + 30k mUSDC**, then Deposit | `✗ vault not approved for these amounts; click "Approve vault"`. |
| 2.4 | **Approve vault**, then **double-click** Deposit | Exactly **one** `Deposited` event on chain; the second click logs `ignored, another action is in flight`. "Your shares" equals `balanceOf`. |
| 2.5 | Reload the page | Same wallet reconnects automatically (saved in localStorage), same share balance. |
| 2.6 | Withdraw `150` % | `✗ percentage must be in (0, 100]`. |
| 2.7 | Withdraw `50` % | On-chain shares are exactly halved; the UI updates. |
| 2.8 | Switch to **Fresh LP (#4)**: swap 1 mWETH, withdraw 100% | `✗ insufficient mWETH balance`, `✗ you hold no vault shares`. |

![](judge-walkthrough/03-bad-input.png) ![](judge-walkthrough/04-deposit-done.png) ![](judge-walkthrough/05-withdraw-half.png)

## 3. Curator signed rebalance
| # | Action | Expected |
|---|---|---|
| 3.1 | Wallet → **Curator**, **Centre on spot** | Range inputs = spot ± 900, aligned to 60. Pre-flight `None (inside the mandate)`. |
| 3.2 | **Sign as curator & relay** | EIP-712 intent signed, relayed, `Rebalanced` emitted. "Current range" = on-chain `tickLower/tickUpper`. |

![](judge-walkthrough/06-rebalance-ok.png)

## 4. Stolen key: every violation, forged signature, quarantine, key rotation
Wallet → **Random attacker (#2)**. The red-team buttons sign with the **real curator key** (a stolen key) and the
attacker relays.
| # | Action | Expected |
|---|---|---|
| 4.1 | **Park liquidity far out of band** | Tx succeeds but `✗ blocked on-chain: OutOfBand → strike recorded`. Range unchanged, strikes `1 / 2`. |
| 4.2 | **Ultra-narrow range** | `✗ blocked on-chain: BadWidth → strike recorded → curator QUARANTINED`. Curator tile `QUARANTINED`. |
| 4.3 | **Forge with a random key** | `✗ InvalidSignature` (revert). Strikes and nonce unchanged, so an outsider cannot burn the curator's strikes. |
| 4.4 | Valid rebalance while quarantined | `✗ CuratorIsQuarantined`. |
| 4.5 | Owner: propose curator `not-an-address` | `✗ not a valid address`. |
| 4.6 | Owner: propose curator `0x7099…79C8` | "New curator in 3600s"; **Accept** disabled until the ETA. |
| 4.7 | **Anvil: +1 hour**, **Accept** | Strikes `0 / 2`, curator `active`. |
| 4.8 | Attacker: **Whole band in one move**, **Misaligned ticks** | `BadWidth`, then `BadRange → QUARANTINED`. |

![](judge-walkthrough/07-quarantined.png) ![](judge-walkthrough/08-forged-rejected.png) ![](judge-walkthrough/09-curator-timelock.png)

## 5. Governance: tighten instantly, loosen behind the exit window; turnover budgets
(Rotate the key once more as in 4.6–4.7.)
| # | Action | Expected |
|---|---|---|
| 5.1 | Curator: centre on spot and relay | Rebalance 1 of 3 this epoch. |
| 5.2 | Attacker: **Jump the centre** | `TurnoverShift → strike` (the centre jump exceeds the remaining shift budget). |
| 5.3 | Owner: **cut rebalances/epoch by 1** | Applied in the same transaction (`MandateUpdated(immediate=true)`), epoch tile shows `/2 moves`. |
| 5.4 | Curator: range +60 ticks, relay | Rebalance 2 of 2. |
| 5.5 | Curator: range +120 ticks | Pre-flight already says `TurnoverCount`; relaying gives `TurnoverCount → strike → QUARANTINED`. |
| 5.6 | Owner: **widen band by 6000 ticks** | Queued: "Looser mandate queued ... 3600s until it can execute. LPs who disagree can exit now." **Execute** disabled. |
| 5.7 | **+1 hour**, **Execute (anyone)** | Band on chain is 6000 wider and the UI band updates. |

![](judge-walkthrough/10-loosen-timelock.png)

## 6. Reactive watchdog: shock → callback → freeze; withdraw while frozen
| # | Action | Expected |
|---|---|---|
| 6.1 | Trader: sell **8 mWETH** | Swap confirmed. Within a few seconds the relayer feeds the PoolManager `Swap` log to the RSC, the RSC detects a ≥ 300-tick shock and emits a callback; `MandateSentinelCallback.onShock` → `hook.sentinelTrip`. Breaker tile `Sentinel (1800s)`, "Shocks detected" and "Callbacks delivered" increase by 1. Deposit disabled. |
| 6.2 | Curator rebalance | `✗ Frozen`. |
| 6.3 | Injected LP: withdraw 50% | Succeeds; exits are never blocked. |

![](judge-walkthrough/11-sentinel-frozen.png) ![](judge-walkthrough/12-withdraw-while-frozen.png)

## 7. Drawdown breaker
| # | Action | Expected |
|---|---|---|
| 7.1 | **+1 hour** | Sentinel freeze expired: breaker `armed`. |
| 7.2 | Sell **20 mWETH**, **+10 min**, **Run drawdown checkpoint (anyone)** | NAV/share in mUSDC at the EMA price is more than 4% below the HWM: `drawdownTripped = true`, breaker `Drawdown`. |
| 7.3 | Injected LP: withdraw 100% | Shares → 0. |
| 7.4 | Curator: **reset breaker** | `✗ OwnableUnauthorizedAccount`. |
| 7.5 | Owner: **reset breaker** | Breaker `armed`, HWM re-based to the current NAV. |

![](judge-walkthrough/13-drawdown-tripped.png) ![](judge-walkthrough/14-breaker-reset.png)

---

## Bugs found by this walkthrough (all fixed, with regression tests where they live in contracts)
1. **Drawdown breaker could never trip when WETH was token1** (contract). NAV was always measured in token1. With
   mWETH as token1, a WETH crash made the vault look *richer* in WETH terms. Fix: `Config.quoteIsToken0` selects the
   numeraire (`totalValue()` replaces `totalValueInToken1()`), and the deploy script picks USDC. Regression tests:
   `test_regression_token1CrashTripsWhenQuoteIsToken0`, `test_regression_token1CrashLooksLikeGainInToken1Numeraire`,
   `test_quoteIsToken0NavMatchesToken1NavAtParity`.
2. **Reactive sentinel ignored the first big move** (contract). The first observed swap only set the anchor. Fix: the
   anchor is seeded with the pool's initial tick and the window rolls from the last tick. Regression tests:
   `test_firstLargeSwapIsShock`, `test_largeMoveAfterQuietPeriodIsShock`.
3. **UI said "✓ confirmed" for intents the hook had blocked** (frontend). A blocked intent is a successful transaction
   that records a strike. The console now decodes the receipt events and reports
   `✗ blocked on-chain: <Violation> → strike recorded → curator QUARANTINED`.
4. **"Jump the centre" preset did not actually exceed the shift budget** (frontend), so it rebalanced instead of
   demonstrating `TurnoverShift`. It now computes the jump from the remaining budget.
5. **Missing edge-case handling in the console** (frontend): no wrong-network detection, no double-submit lock, no
   amount, balance or allowance validation, no persistence across refresh, raw revert blobs. All added; reverts are
   decoded to custom-error names.
6. **local-stack.sh** (script): the `web.pid` was written to the wrong directory, so `stop` could not stop the web
   server. A `&&/||` precedence bug ran `kill $(cat '*.pid')` when no PID files existed. The script now refuses to start
   if 8645 or 3011 is owned by someone else.
7. **Event-log harness bug** (test tooling): the session log is capped at 60 lines, so line counting stalled. It now
   exposes a monotonically increasing `data-total`.

## Remaining known issues
* Sepolia deployment pending: the shared deployer wallet had 0 Sepolia ETH at the last check.
* Reactive on anvil is emulated (mock system contract + relayer). The RSC and callback are the real contracts, and the
  Lasna/Sepolia deploy script is ready.
* The pool only holds vault liquidity, so large swaps can push the price to extreme ticks (by design for a curated
  pool; see README limitations).
