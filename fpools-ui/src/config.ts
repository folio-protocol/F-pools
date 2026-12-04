import { defineChain, type Address, zeroAddress } from "viem";
import type { PoolConfig } from "./pools";

const rpc = import.meta.env.VITE_RPC_URL as string | undefined;

const chainId = Number(import.meta.env.VITE_CHAIN_ID ?? 4663);
export const isLocalDemo = chainId === 31337;

/** Robinhood Chain (4663) by default; `VITE_CHAIN_ID=31337` points the UI at a local Anvil demo. */
export const robinhoodChain = defineChain({
  id: chainId,
  name: isLocalDemo ? "Anvil (local demo)" : "Robinhood Chain",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: {
    default: {
      http: [
        rpc ??
          (isLocalDemo
            ? "http://127.0.0.1:8545"
            : "https://robinhood-mainnet.g.alchemy.com/v2/demo"),
      ],
    },
  },
});

const DEFAULT_QUOTE = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168" as Address;
const DEFAULT_POOL_MANAGER =
  "0x8366a39CC670B4001A1121B8F6A443A643e40951" as Address;
const DEFAULT_POSITION_MANAGER =
  "0x58daec3116aae6D93017bAAea7749052E8a04fA7" as Address;
const DEFAULT_V4_QUOTER =
  "0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94" as Address;
/** Official Robinhood Chain Universal Router (V2.1.1). */
const DEFAULT_UNIVERSAL_ROUTER =
  "0x8876789976dEcBfCbBbe364623C63652db8C0904" as Address;

/** Same on all chains (Uniswap Permit2). */
export const PERMIT2_ADDRESS =
  "0x000000000022D473030F116dDEE9F6B43aC78BA3" as Address;

export const MAX_UINT160 = (1n << 160n) - 1n;
export const MAX_UINT48 = (1n << 48n) - 1n;

function addr(key: string, fallback: Address = zeroAddress): Address {
  const v = import.meta.env[key] as string | undefined;
  if (!v || v.length < 42) return fallback;
  return v as Address;
}

function addrWithAliases(
  primary: string,
  aliases: string[],
  fallback: Address,
): Address {
  const v = import.meta.env[primary] as string | undefined;
  if (v && v.length >= 42) return v as Address;
  for (const k of aliases) {
    const a = import.meta.env[k] as string | undefined;
    if (a && a.length >= 42) return a as Address;
  }
  return fallback;
}

/** Shared chain infra — per-market hook/synth live in `pools.ts`. */
export const addresses = {
  quote: addr("VITE_QUOTE", DEFAULT_QUOTE),
  poolManager: addr("VITE_POOL_MANAGER", DEFAULT_POOL_MANAGER),
  positionManager: addr("VITE_POSITION_MANAGER", DEFAULT_POSITION_MANAGER),
  v4Quoter: addr("VITE_V4_QUOTER", DEFAULT_V4_QUOTER),
  universalRouter: addrWithAliases(
    "VITE_UNIVERSAL_ROUTER",
    ["VITE_SWAP_ROUTER"],
    DEFAULT_UNIVERSAL_ROUTER,
  ),
  v4SwapRouter: addr("VITE_V4_SWAP_ROUTER"),
  factory: addr("VITE_FACTORY"),
  lens: addr("VITE_LENS"),
};

export function buildPoolKey(pool: PoolConfig) {
  const c0 =
    pool.synth.toLowerCase() < addresses.quote.toLowerCase()
      ? pool.synth
      : addresses.quote;
  const c1 = c0 === pool.synth ? addresses.quote : pool.synth;
  return {
    currency0: c0,
    currency1: c1,
    fee: pool.fee,
    tickSpacing: pool.tickSpacing,
    hooks: pool.hook,
  } as const;
}

export function zeroForOneBuySynth(pool: PoolConfig): boolean {
  const synthIs0 = pool.synth.toLowerCase() < addresses.quote.toLowerCase();
  return synthIs0 ? false : true;
}

export function zeroForOneSellSynth(pool: PoolConfig): boolean {
  return !zeroForOneBuySynth(pool);
}

export const WAD = 10n ** 18n;

export function formatWadUsd(v: bigint, decimals = 2): string {
  const whole = v / WAD;
  const frac = (v % WAD) / 10n ** (18n - BigInt(decimals));
  return `${whole}.${frac.toString().padStart(decimals, "0")}`;
}

export function formatCapacity(wad: bigint): string {
  if (wad > 10n ** 30n) return "∞";
  const pct = Number(wad) / 1e16;
  return `${pct.toFixed(1)}% headroom`;
}

/** Leverage multiplier (WAD, e.g. 5e18 → "5.00×"). Two decimals so small short-side values stay visible. */
export function formatLeverage(wad: bigint): string {
  return `${formatWadUsd(wad, 2)}×`;
}
