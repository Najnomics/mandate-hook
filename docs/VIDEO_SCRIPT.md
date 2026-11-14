# Mandate Hook — UHI11 presentation script

Record this in your own voice. Do **not** use an AI voiceover (the official rules require a human voice). Speak naturally, about 130 words a minute. The spoken text below is ~620 words, a little under five minutes.

This script is paced to the **live Unichain Sepolia** console at [https://mandate-hook.vercel.app](https://mandate-hook.vercel.app) and the explorer transactions already in the README. After you record, send the audio file and we will mux it under a silent screen capture timed to these marks.

Judges score: Original idea 30% · Unique execution 25% · Impact 20% · Functionality 15% · Presentation 10%. The first two minutes carry the idea, the comparison, and how the hook actually works. The rest is the live proof.

---

### 0:00–0:25  The problem

**SAY:** Curated liquidity vaults ask LPs to trust one hot key. That key can move every dollar in the pool, at any time, to any tick range. If it's stolen, or if the curator goes rogue, they can park liquidity out of range and trade against it, churn the position for MEV, or keep "managing" through a crash. Today the only protection is a promise. Mandate Hook turns that promise into code inside the Uniswap v4 pool.

**SHOW:** Open [https://mandate-hook.vercel.app](https://mandate-hook.vercel.app). The live console header: "An investment policy a curator key physically cannot break." Network dropdown set to Unichain Sepolia.

---

### 0:25–1:20  How the hook works

**SAY:** The hook is the vault. LPs deposit and receive shares. Nobody else can add or remove liquidity, so the pool only holds mandate-governed inventory. The curator never touches the tokens. They sign an EIP-712 rebalance intent — a new tick range, a nonce, and a deadline — and anyone can relay it. The hook checks the signature: ordinary ECDSA, EIP-7702 wallets, or ERC-1271 for a Safe. Then it checks the mandate: allowed band, legal width, epoch turnover budget, and whether the EMA agrees with the spot price. If yes, the range moves. If the signature is junk, it just reverts. If the signature is valid but the move is off-mandate, the hook does not execute. It records a strike. Enough strikes and that key is quarantined.

**SHOW:** "Mandate and position" card — allowed band, current range, width limits, epoch turnover. Then the curator console and the pre-flight line.

---

### 1:20–1:50  Guards that aren't the curator's fault

**SAY:** Two other breakers sit on top. A drawdown check freezes active management if NAV per share falls too far below the high-water mark. And a Reactive Network watchdog — a contract on Lasna, not a keeper bot — watches swaps on this pool. If the tick jumps by three hundred or more in a short window, it calls back through the official Unichain Sepolia proxy and freezes the curator. LPs can always withdraw, even when a breaker is on. Tightening the mandate is instant. Loosening it waits out an exit window, so LPs who disagree can leave first.

**SHOW:** Breaker stat, Reactive watchdog panel, and the governance card with the queued looser mandate and countdown.

---

### 1:50–2:20  What's different

**SAY:** Past hookathon projects in this theme added more automation — auto-rebalancers that move liquidity for you. Mandate Hook adds accountability. Atrium listed bounded curator permissions, signed-intent rebalancing, and an on-chain curator track record as open white space. This hook ships all three in one mechanism, and it treats a stolen key as a first-class threat, not something out of scope.

**SHOW:** Stay on the console. Highlight the strike counter, the quarantined curator, and the event feed — that is the on-chain track record.

---

### 2:20–3:00  Live testnet, the happy path

**SAY:** This is the real Unichain Sepolia deployment, talking to Uniswap's canonical v4 PoolManager. We opened the pool, seeded the vault, ran ordinary swaps, and then the curator signed a legal rebalance — tightening the range around the market. The hook executed it. You can see the current range here, and the rebalance in the event feed. I'll open the transaction on the explorer.

**SHOW:** Range visualiser at `[-81000, -79200]`. Click the `Rebalanced` event's tx link, or open [the rebalance transaction](https://sepolia.uniscan.xyz/tx/0x760742f1fe8c74305abe916b5dcde9f239cdd07a3a01fc525adf8068c0319bcc). Hold the explorer confirmation for a couple of seconds, then return to the console.

---

### 3:00–3:40  Red team

**SAY:** Now the stolen-key test. We took the same curator key and asked it to park liquidity far below the allowed band — a dump range. The hook refused, recorded an out-of-band strike, and left the position alone. Then we tried an ultra-narrow range, the kind you'd use to harvest fees and get pushed out. Second strike. The key is now quarantined. A valid signature, a blocked move, a permanent on-chain record. Junk signatures wouldn't have counted.

**SHOW:** Curator status "QUARANTINED", strikes `2 / 2`. Event feed: `MandateViolation` (OutOfBand), `MandateViolation` (BadWidth), `CuratorQuarantined`, `BreakerTripped` (Quarantine). Optionally open [the first strike](https://sepolia.uniscan.xyz/tx/0x0434bab28dc8492776f42ac426deed3d32458ca1f35dab7b5b80606e7fe4246e) and [the quarantine transaction](https://sepolia.uniscan.xyz/tx/0x5f23d3b64eca2da80d86c39ee6335c236fbcac25bd5d046ebad7c0845b857729).

---

### 3:40–4:20  Sentinel and exit

**SAY:** After that we sold a large amount of WETH and pushed the pool about three hundred and fifty ticks. The Reactive contract on Lasna saw the shock and, with no keeper, delivered a callback through the official proxy. The hook froze the curator. You can see one shock detected and one callback delivered. Then an LP withdrew half their shares while the breaker was still on. Exit always works. A looser mandate is queued, but it cannot take effect until the exit window expires.

**SHOW:** Reactive panel: shocks `1`, callbacks `1`. Breaker showing Sentinel. Open [the callback transaction](https://sepolia.uniscan.xyz/tx/0xa27f7717b6afbc800eac0ce6974c005d535e3bfd36f4eed5ea31019b99fa9b62). Then the `Withdrawn` event and [the withdraw transaction](https://sepolia.uniscan.xyz/tx/0x060925fbb7275de1c6a5b201edb924e52f9b8115ecdf732eb984ab1ad751200a). End on the governance card with the pending looser mandate.

---

### 4:20–4:50  Close

**SAY:** So that's Mandate Hook. The curator can still do their job, but only inside the policy LPs agreed to. A stolen key gets itself quarantined. A market shock freezes management. And LPs never lose the door. The contracts are verified, the transactions are on Unichain Sepolia, and the code is in the repo. Thank you.

**SHOW:** Footer of the console, hook address [`0x9054db4444555AA01155dCEb540728791F8c3A40`](https://sepolia.uniscan.xyz/address/0x9054db4444555AA01155dCEb540728791F8c3A40). Hold a wide shot of the live dashboard at [https://mandate-hook.vercel.app](https://mandate-hook.vercel.app) until the thank-you lands, then fade out.

---

## Recording notes

- Record against the public production console: [https://mandate-hook.vercel.app](https://mandate-hook.vercel.app).
- Keep the total video under five minutes. If a section runs long, cut from the explorer dwells, not from the problem / mechanism / comparison.
- Do not add background music that drowns the voice. A little room tone is fine.
- If a live panel has moved on (the sentinel cooldown may have expired; the curator stays quarantined), say what the screen actually shows. The event feed and the explorer links are the lasting proof.
- After you record, send a WAV or high-quality MP3 and we will line it up to a silent capture of this same flow.
