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
  rpcUrls: { default: { http: [process.env.NEXT_PUBLIC_ANVIL_RPC ?? "http://127.0.0.1:8545"] } },
});

export const CHAINS: Record<number, Chain> = { 31337: anvil, 11155111: sepolia, 1301: unichainSepolia };

export type Deployment = {
  chainId: number; poolManager: Address; hook: Address; lens: Address; token0: Address; token1: Address;
  weth: Address; usdc: Address; owner: Address; curator: Address; poolId: `0x${string}`; centreTick: number;
  swapRouter: Address;
};

export const DEPLOYMENTS = deployments as unknown as Record<string, Deployment>;

export function publicClientFor(chainId: number): PublicClient {
  const chain = CHAINS[chainId];
  const rpc = process.env[`NEXT_PUBLIC_RPC_${chainId}`];
  return createPublicClient({ chain, transport: http(rpc) }) as PublicClient;
}

// Well-known anvil dev keys (public, local chain only): #0 owner/LP/keeper, #1 curator, #2 attacker.
export const ANVIL_KEYS: Record<string, `0x${string}`> = {
  "Owner / LP (anvil #0)": "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
  "Curator (anvil #1)": "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d",
  "Random attacker (anvil #2)": "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a",
};

export type Signer = { wallet: WalletClient; address: Address; label: string; local?: PrivateKeyAccount };

export function localSigner(chainId: number, label: string): Signer {
  const account = privateKeyToAccount(ANVIL_KEYS[label]);
  const wallet = createWalletClient({ account, chain: CHAINS[chainId], transport: http(CHAINS[chainId].rpcUrls.default.http[0]) });
  return { wallet, address: account.address, label, local: account };
}

export async function injectedSigner(chainId: number): Promise<Signer> {
  const eth = (globalThis as unknown as { ethereum?: { request: (a: unknown) => Promise<unknown> } }).ethereum;
  if (!eth) throw new Error("No injected wallet found (install MetaMask/Rabby)");
  const [address] = (await eth.request({ method: "eth_requestAccounts" })) as Address[];
  try {
    await eth.request({ method: "wallet_switchEthereumChain", params: [{ chainId: `0x${chainId.toString(16)}` }] });
  } catch { /* user may already be on the chain or must add it */ }
  const wallet = createWalletClient({ account: address, chain: CHAINS[chainId], transport: custom(eth) });
  return { wallet, address, label: "Injected wallet" };
}
