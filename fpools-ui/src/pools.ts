import type { Address } from "viem";

export type PoolStatus = "active" | "legacy";

export type OracleKind = "crypto" | "stock";

export type OverlaySource =
  | { kind: "crypto"; twapPool: Address }
  | { kind: "stock"; chainlinkFeed: Address }
  | { kind: "none" };

export type PoolOrigin = "folio" | "open";

export type PoolConfig = {
  id: string;
  name: string;
  symbol: string;
  underlying: string;
  hook: Address;
  synth: Address;
  fee: number;
  tickSpacing: number;
  status: PoolStatus;
  oracleKind: OracleKind;
  twapPool?: Address;
  chainlinkFeed?: Address;
  origin?: PoolOrigin;
  note?: string;
};

export function overlaySource(pool: PoolConfig): OverlaySource {
  switch (pool.oracleKind) {
    case "crypto":
      return pool.twapPool
        ? { kind: "crypto", twapPool: pool.twapPool }
        : { kind: "none" };
    case "stock":
      return pool.chainlinkFeed
        ? { kind: "stock", chainlinkFeed: pool.chainlinkFeed }
        : { kind: "none" };
    default: {
      const _never: never = pool.oracleKind;
      return _never;
    }
  }
}

/**
 * Manual catalog of FPools markets on Robinhood Chain.
 * Add a row after each `DeployFPools.s.sol` broadcast (hook + synth from run-latest.json).
 */
export const POOLS: PoolConfig[] = [];

/**
 * Local demo market, injected by `make demo` via `.env.demo` (VITE_DEMO_*).
 * Absent in a normal build, so the production catalog stays empty until a market is added above.
 */
const demoHook = import.meta.env.VITE_DEMO_HOOK as Address | undefined;
const demoSynth = import.meta.env.VITE_DEMO_SYNTH as Address | undefined;
const demoFeed = import.meta.env.VITE_DEMO_FEED as Address | undefined;
if (demoHook && demoSynth) {
  POOLS.push({
    id: "nvdax5-demo",
    name: "NVDAx5",
    symbol: "NVDAx5",
    underlying: "NVDA",
    hook: demoHook,
    synth: demoSynth,
    fee: 3000,
    tickSpacing: 60,
    status: "active",
    oracleKind: "stock",
    chainlinkFeed: demoFeed,
    note: "Local demo · mock feed you control",
  });
}

export function getPool(
  id: string | undefined,
  catalog: PoolConfig[] = POOLS,
): PoolConfig | undefined {
  if (!id) return undefined;
  const lower = id.toLowerCase();
  return catalog.find(
    (p) => p.id === id || p.id.toLowerCase() === lower || p.hook.toLowerCase() === lower,
  );
}

export function mergeCatalog(open: PoolConfig[]): PoolConfig[] {
  const seen = new Set(POOLS.map((p) => p.hook.toLowerCase()));
  return [
    ...POOLS,
    ...open.filter((p) => !seen.has(p.hook.toLowerCase())),
  ];
}

/** Soft token plate color — one hue per underlying, Folio green as fallback. */
export function tokenTint(underlying: string): string {
  switch (underlying) {
    case "TSLA":
      return "#ff5a4f";
    case "PONS":
      return "#c8f04d";
    case "NVDA":
      return "#5cdf86";
    default:
      return "#5cdf86";
  }
}

/** Darker stroke for charts — plate tints wash out on cream. */
export function chartOverlayColor(underlying: string): string {
  switch (underlying) {
    case "TSLA":
      return "#d63b32";
    case "PONS":
      return "#2f7a14";
    case "NVDA":
      return "#1a8a4a";
    default:
      return "#1a8a4a";
  }
}
