// Local Reactive Network emulator for anvil. Watches PoolManager.Swap for the Mandate pool, calls the deployed
// MandateSentinelReactive.react() as the system contract (0x8888…), then delivers every requested callback through the
// mock callback proxy (which injects the RSC address into the first argument, like the real proxy).
// Usage: node frontend/scripts/reactive-relayer.mjs [rpc]
import fs from "node:fs";
import path from "node:path";
import { createPublicClient, createWalletClient, http, parseAbi, parseAbiItem } from "viem";
import { privateKeyToAccount } from "viem/accounts";

const root = path.resolve(import.meta.dirname, "../..");
const dep = JSON.parse(fs.readFileSync(`${root}/deployments/31337.json`, "utf8"));
const rpc = process.argv[2] ?? process.env.RPC ?? "http://127.0.0.1:8645";
const SYSTEM = "0x8888888888888888888888888888888888888888";
const chain = { id: 31337, name: "anvil", nativeCurrency: { name: "ETH", symbol: "ETH", decimals: 18 }, rpcUrls: { default: { http: [rpc] } } };
const pc = createPublicClient({ chain, transport: http(rpc) });
const relayer = createWalletClient({ account: privateKeyToAccount("0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6"), chain, transport: http(rpc) }); // anvil #3
const sysWallet = createWalletClient({ account: SYSTEM, chain, transport: http(rpc) });

const swapEvent = parseAbiItem("event Swap(bytes32 indexed id, address indexed sender, int128 amount0, int128 amount1, uint160 sqrtPriceX96, uint128 liquidity, int24 tick, uint24 fee)");
const rscAbi = parseAbi([
  "function react((uint256 chainId,address contractAddress,uint256 topic0,uint256 topic1,uint256 topic2,uint256 topic3,bytes data,uint256 blockNumber,uint256 opCode,uint256 blockHash,uint256 txHash,uint256 logIndex) log_)",
]);
const sysAbi = parseAbi([
  "function callbackCount() view returns (uint256)",
  "function callbackAt(uint256) view returns ((uint256 chainId,address recipient,uint64 gasLimit,bytes payload))",
  "function deliver(address rsc,address recipient,bytes payload) returns (bool ok, bytes ret)",
]);

await pc.request({ method: "anvil_impersonateAccount", params: [SYSTEM] });
await pc.request({ method: "anvil_setBalance", params: [SYSTEM, "0x56BC75E2D63100000"] });
let from = await pc.getBlockNumber();
let delivered = Number(await pc.readContract({ address: SYSTEM, abi: sysAbi, functionName: "callbackCount" }));
console.log(`[relayer] watching pool ${dep.poolId.slice(0, 10)}… from block ${from} on ${rpc}`);

async function tick() {
  const to = await pc.getBlockNumber();
  if (to < from) return;
  const logs = await pc.getLogs({ address: dep.poolManager, event: swapEvent, args: { id: dep.poolId }, fromBlock: from, toBlock: to });
  from = to + 1n;
  for (const l of logs) {
    const rec = {
      chainId: 31337n, contractAddress: l.address, topic0: BigInt(l.topics[0]), topic1: BigInt(l.topics[1]),
      topic2: BigInt(l.topics[2]), topic3: 0n, data: l.data, blockNumber: l.blockNumber, opCode: 3n,
      blockHash: BigInt(l.blockHash), txHash: BigInt(l.transactionHash), logIndex: BigInt(l.logIndex),
    };
    const h = await sysWallet.writeContract({ address: dep.rsc, abi: rscAbi, functionName: "react", args: [rec] });
    await pc.waitForTransactionReceipt({ hash: h });
    console.log(`[relayer] react() swap tick=${l.args.tick} block=${l.blockNumber}`);
  }
  const n = Number(await pc.readContract({ address: SYSTEM, abi: sysAbi, functionName: "callbackCount" }));
  for (; delivered < n; delivered++) {
    const cb = await pc.readContract({ address: SYSTEM, abi: sysAbi, functionName: "callbackAt", args: [BigInt(delivered)] });
    const h = await relayer.writeContract({ address: dep.callbackProxy, abi: sysAbi, functionName: "deliver", args: [dep.rsc, cb.recipient, cb.payload], gas: 1_000_000n });
    const r = await pc.waitForTransactionReceipt({ hash: h });
    console.log(`[relayer] delivered callback #${delivered} to ${cb.recipient}: ${r.status}`);
  }
}
for (;;) {
  try { await tick(); } catch (e) { console.error("[relayer]", e.shortMessage ?? e.message); }
  await new Promise((r) => setTimeout(r, 1000));
}
