"use client";
import {
  createPublicClient, createWalletClient, custom, http, defineChain,
  type Address, type Chain, type PublicClient, type WalletClient,
} from "viem";
import { privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";
import { sepolia, unichainSepolia } from "viem/chains";
import deployments from "@/deployments.json";

export const anvil = defineChain({
  id: 31337, name: "Anvil", nativeCurrency: { name: "ETH", symbol: "ETH", decimals: 18 },
  rpcUrls: { default: { http: [process.env.NEXT_PUBLIC_ANVIL_RPC ?? "http://127.0.0.1:8645"] } },
});

export const lasna = defineChain({
  id: 5318007,
  name: "Reactive Lasna",
  nativeCurrency: { name: "REACT", symbol: "REACT", decimals: 18 },
  rpcUrls: { default: { http: [process.env.NEXT_PUBLIC_RPC_5318007 ?? "https://lasna-rpc.rnk.dev/"] } },
  blockExplorers: { default: { name: "Reactscan", url: "https://lasna-omni.reactscan.net" } },
});

export const CHAINS: Record<number, Chain> = { 31337: anvil, 11155111: sepolia, 1301: unichainSepolia, 5318007: lasna };
export const CHAIN_NAMES: Record<number, string> = {
  31337: "Anvil (local)", 11155111: "Ethereum Sepolia", 1301: "Unichain Sepolia", 5318007: "Reactive Lasna",
};

export const EXPLORERS: Record<number, string> = {
  1301: process.env.NEXT_PUBLIC_EXPLORER_1301 ?? "https://sepolia.uniscan.xyz",
  11155111: "https://sepolia.etherscan.io",
  5318007: "https://lasna-omni.reactscan.net",
  31337: "",
};

export const explorerAddress = (chainId: number, address: string) =>
  EXPLORERS[chainId] ? `${EXPLORERS[chainId]}/address/${address}` : "";
export const explorerTx = (chainId: number, hash: string) =>
  EXPLORERS[chainId] ? `${EXPLORERS[chainId]}/tx/${hash}` : "";

export type Deployment = {
  chainId: number; poolManager: Address; hook: Address; lens: Address; token0: Address; token1: Address;
  weth: Address; usdc: Address; owner: Address; curator: Address; poolId: `0x${string}`; centreTick: number;
  swapRouter: Address; rsc?: Address; callback?: Address; callbackProxy?: Address; reactiveChainId?: number;
};

export const DEPLOYMENTS = deployments as unknown as Record<string, Deployment>;

/** Prefer an explicit env override, then Unichain Sepolia if deployed, then any available chain. */
export function defaultChainId(): number {
  const env = process.env.NEXT_PUBLIC_DEFAULT_CHAIN_ID;
  if (env && DEPLOYMENTS[env]) return Number(env);
  if (DEPLOYMENTS["1301"]) return 1301;
  if (DEPLOYMENTS["11155111"]) return 11155111;
  const ids = Object.keys(DEPLOYMENTS);
  return ids.length ? Number(ids[0]) : 31337;
}

export function publicClientFor(chainId: number): PublicClient {
  const chain = CHAINS[chainId];
  const rpc = process.env[`NEXT_PUBLIC_RPC_${chainId}`];
  return createPublicClient({ chain, transport: http(rpc ?? chain.rpcUrls.default.http[0]), pollingInterval: 500 }) as PublicClient;
}

// Well-known anvil dev keys (public, local chain only).
export const ANVIL_KEYS: Record<string, `0x${string}`> = {
  "Owner / LP (anvil #0)": "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
  "Curator (anvil #1)": "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d",
  "Random attacker / new LP (anvil #2)": "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a",
  "Fresh LP, no tokens (anvil #4)": "0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a",
};
export const INJECTED = "Injected wallet";

export type Signer = { wallet: WalletClient; address: Address; label: string; local?: PrivateKeyAccount; walletChainId: number };

type Eip1193 = { request: (a: { method: string; params?: unknown[] }) => Promise<unknown>; on?: (e: string, f: (...a: unknown[]) => void) => void; removeListener?: (e: string, f: (...a: unknown[]) => void) => void };
export const injectedProvider = () => (globalThis as unknown as { ethereum?: Eip1193 }).ethereum;

export function localSigner(chainId: number, label: string): Signer {
  const account = privateKeyToAccount(ANVIL_KEYS[label]);
  const wallet = createWalletClient({ account, chain: CHAINS[chainId], transport: http(CHAINS[chainId].rpcUrls.default.http[0]) });
  return { wallet, address: account.address, label, local: account, walletChainId: chainId };
}

export async function injectedSigner(chainId: number, request = true): Promise<Signer> {
  const eth = injectedProvider();
  if (!eth) throw new Error("No injected wallet found (install MetaMask/Rabby)");
  const accounts = (await eth.request({ method: request ? "eth_requestAccounts" : "eth_accounts" })) as Address[];
  if (!accounts.length) throw new Error("Wallet is locked or no account authorised");
  const walletChainId = Number(await eth.request({ method: "eth_chainId" }));
  const wallet = createWalletClient({ account: accounts[0], chain: CHAINS[chainId], transport: custom(eth) });
  return { wallet, address: accounts[0], label: INJECTED, walletChainId };
}

export async function switchInjected(chainId: number) {
  const eth = injectedProvider();
  if (!eth) return;
  try {
    await eth.request({ method: "wallet_switchEthereumChain", params: [{ chainId: `0x${chainId.toString(16)}` }] });
  } catch {
    const c = CHAINS[chainId];
    const rpc = process.env[`NEXT_PUBLIC_RPC_${chainId}`] ?? c.rpcUrls.default.http[0];
    await eth.request({ method: "wallet_addEthereumChain", params: [{ chainId: `0x${chainId.toString(16)}`, chainName: c.name, nativeCurrency: c.nativeCurrency, rpcUrls: [rpc] }] });
  }
}
