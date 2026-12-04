import { keepPreviousData, useQuery } from "@tanstack/react-query";
import { parseAbiItem, type Address, type PublicClient } from "viem";
import { usePublicClient } from "wagmi";
import { aggregatorV3Abi, erc20Abi, uniswapV3PoolAbi } from "./abis";
import { addresses } from "./config";
import { overlaySource, type PoolConfig } from "./pools";

export type ChartRange = "1H" | "1D" | "7D" | "All";

export type ChartPoint = { time: number; value: number };

export type PoolChartData = {
  mark: ChartPoint[];
  overlay: ChartPoint[];
  overlayLabel: string;
};

type BlockWindow = {
  fromBlock: bigint;
  toBlock: bigint;
  fromTs: number;
  toTs: number;
  secPerBlock: number;
};

const LOG_CHUNK = 8_000n;
const MAX_POINTS = 400;
/** Robinhood Chain block time — measured ~0.1s. Skip a second getBlock. */
const SEC_PER_BLOCK = 0.1;

const MARKED = parseAbiItem(
  "event Marked(uint256 pOracle, uint256 pTarget, uint256 leverage)",
);

export const CHART_RANGES: ChartRange[] = ["1H", "1D", "7D", "All"];

export function defaultChartRange(pool: PoolConfig): ChartRange {
  switch (pool.oracleKind) {
    case "crypto":
      return "1H";
    case "stock":
      return "1D";
    default: {
      const _never: never = pool.oracleKind;
      return _never;
    }
  }
}

export function rangeLookbackSec(range: ChartRange): number {
  switch (range) {
    case "1H":
      return 3600;
    case "1D":
      return 86_400;
    case "7D":
      return 604_800;
    case "All":
      return 14 * 86_400;
    default: {
      const _never: never = range;
      return _never;
    }
  }
}

function sampleCount(range: ChartRange): number {
  switch (range) {
    case "1H":
      return 8;
    case "1D":
      return 8;
    case "7D":
    case "All":
      return 12;
    default: {
      const _never: never = range;
      return _never;
    }
  }
}

/** One getLogs page (~13 min at 0.1s/block). No multi-day scans. */
function maxLogBlocks(range: ChartRange): bigint {
  switch (range) {
    case "1H":
    case "1D":
    case "7D":
    case "All":
      return LOG_CHUNK;
    default: {
      const _never: never = range;
      return _never;
    }
  }
}

export function overlayCaption(pool: PoolConfig): string {
  const src = overlaySource(pool);
  switch (src.kind) {
    case "crypto":
      return `${pool.underlying} spot`;
    case "stock":
      return `${pool.underlying} oracle`;
    case "none":
      return "";
    default: {
      const _never: never = src;
      return _never;
    }
  }
}

export function wadToFloat(wad: bigint): number {
  return Number(wad) / 1e18;
}

export function uniqueTimes(points: ChartPoint[]): ChartPoint[] {
  const sorted = [...points].sort((a, b) => a.time - b.time);
  const out: ChartPoint[] = [];
  for (const p of sorted) {
    if (!Number.isFinite(p.value) || p.value <= 0) continue;
    const t = Math.floor(p.time);
    if (t <= 0) continue;
    const last = out[out.length - 1];
    if (last && t === last.time) {
      last.value = p.value;
    } else {
      out.push({ time: t, value: p.value });
    }
  }
  return out;
}

export function downsample(points: ChartPoint[], max = MAX_POINTS): ChartPoint[] {
  if (points.length <= max) return points;
  const out: ChartPoint[] = [];
  const step = (points.length - 1) / (max - 1);
  for (let i = 0; i < max; i++) {
    out.push(points[Math.round(i * step)]!);
  }
  return uniqueTimes(out);
}

export function withLivePoint(
  points: ChartPoint[],
  value: number | undefined,
  now = Math.floor(Date.now() / 1000),
): ChartPoint[] {
  if (value === undefined || !Number.isFinite(value) || value <= 0) return points;
  const next = points.map((p) => ({ ...p }));
  const last = next[next.length - 1];
  if (last && last.time >= now) {
    last.value = value;
    return next;
  }
  const time = last && now <= last.time ? last.time + 1 : now;
  next.push({ time, value });
  return uniqueTimes(next);
}

export function seriesDelta(points: ChartPoint[]): {
  abs: number;
  pct: number;
} | null {
  if (points.length < 2) return null;
  const first = points[0]!.value;
  const last = points[points.length - 1]!.value;
  if (first <= 0) return null;
  return { abs: last - first, pct: ((last - first) / first) * 100 };
}

function lnBig(x: bigint): number {
  if (x <= 0n) return Number.NaN;
  const s = x.toString();
  if (s.length < 15) return Math.log(Number(x));
  const n = Number(s.slice(0, 15));
  return Math.log(n) + (s.length - 15) * Math.LN10;
}

/** Uniswap v3 token1-per-token0, human units. */
export function sqrtPriceToToken1PerToken0(
  sqrtPriceX96: bigint,
  dec0: number,
  dec1: number,
): number {
  const ln = 2 * lnBig(sqrtPriceX96) - 192 * Math.LN2 + (dec0 - dec1) * Math.LN10;
  return Math.exp(ln);
}

function quotePerBase(
  sqrtPriceX96: bigint,
  token0: Address,
  quote: Address,
  dec0: number,
  dec1: number,
): number {
  const token1PerToken0 = sqrtPriceToToken1PerToken0(sqrtPriceX96, dec0, dec1);
  if (!Number.isFinite(token1PerToken0) || token1PerToken0 <= 0) return Number.NaN;
  const token0IsQuote = token0.toLowerCase() === quote.toLowerCase();
  return token0IsQuote ? 1 / token1PerToken0 : token1PerToken0;
}

function blockTime(window: BlockWindow, block: bigint): number {
  return window.toTs - Number(window.toBlock - block) * window.secPerBlock;
}

async function windowBlocks(
  client: PublicClient,
  lookbackSec: number,
): Promise<BlockWindow> {
  const latest = await client.getBlock();
  const toBlock = latest.number;
  const toTs = Number(latest.timestamp);
  const secPerBlock = SEC_PER_BLOCK;
  const need = Math.ceil(lookbackSec / secPerBlock);
  let fromBlock = toBlock - BigInt(need);
  if (fromBlock < 0n) fromBlock = 0n;
  return {
    fromBlock,
    toBlock,
    fromTs: toTs - lookbackSec,
    toTs,
    secPerBlock,
  };
}

async function getLogsOnce<T>(
  fetchChunk: (from: bigint, to: bigint) => Promise<T[]>,
  fromBlock: bigint,
  toBlock: bigint,
): Promise<T[]> {
  try {
    return await fetchChunk(fromBlock, toBlock);
  } catch {
    return [];
  }
}

/** Mark series and the oracle print each mark was taken from (both from `Marked`). */
export type MarkedSeries = { mark: ChartPoint[]; oracle: ChartPoint[] };

/**
 * Block -> unix time. Reads the real timestamps of the first and last log blocks and
 * interpolates between them, so block cadence (0.1 s on Robinhood, one tx per block on Anvil)
 * does not have to be guessed. Falls back to the fixed estimate if either read fails.
 */
async function blockClock(
  client: PublicClient,
  window: BlockWindow,
  blocks: bigint[],
): Promise<(b: bigint) => number> {
  const fallback = (b: bigint) => blockTime(window, b);
  if (blocks.length === 0) return fallback;
  let lo = blocks[0]!;
  let hi = blocks[0]!;
  for (const b of blocks) {
    if (b < lo) lo = b;
    if (b > hi) hi = b;
  }
  try {
    const [a, z] = await Promise.all([
      client.getBlock({ blockNumber: lo }),
      client.getBlock({ blockNumber: hi }),
    ]);
    const t0 = Number(a.timestamp);
    const t1 = Number(z.timestamp);
    if (hi === lo) return () => t0;
    const per = (t1 - t0) / Number(hi - lo);
    return (b: bigint) => t0 + Number(b - lo) * per;
  } catch {
    return fallback;
  }
}

export async function fetchMarked(
  client: PublicClient,
  riskAddr: Address,
  window: BlockWindow,
  range: ChartRange,
): Promise<MarkedSeries> {
  type MarkedLog = {
    args: { pOracle?: bigint; pTarget?: bigint };
    blockNumber: bigint;
  };

  const pull = async (fromBlock: bigint, toBlock: bigint) =>
    client.getLogs({
      address: riskAddr,
      event: MARKED,
      fromBlock,
      toBlock,
      strict: true,
    }) as Promise<MarkedLog[]>;

  const cap = maxLogBlocks(range);
  const floor = window.toBlock > cap ? window.toBlock - cap : 0n;
  const from = window.fromBlock > floor ? window.fromBlock : floor;
  const logs = await getLogsOnce(pull, from, window.toBlock);

  const clock = await blockClock(client, window, logs.map((l) => l.blockNumber));
  const mark: ChartPoint[] = [];
  const oracle: ChartPoint[] = [];
  for (const log of logs) {
    const time = clock(log.blockNumber);
    if (log.args.pTarget !== undefined) mark.push({ time, value: wadToFloat(log.args.pTarget) });
    if (log.args.pOracle !== undefined) oracle.push({ time, value: wadToFloat(log.args.pOracle) });
  }
  return {
    mark: downsample(uniqueTimes(mark)),
    oracle: downsample(uniqueTimes(oracle)),
  };
}

function prevRound(roundId: bigint): bigint | null {
  const phase = roundId >> 64n;
  const agg = roundId & ((1n << 64n) - 1n);
  if (agg <= 1n) return null;
  return (phase << 64n) + (agg - 1n);
}

async function fetchChainlink(
  client: PublicClient,
  feed: Address,
  fromTs: number,
): Promise<ChartPoint[]> {
  const [decimals, latest] = await Promise.all([
    client.readContract({
      address: feed,
      abi: aggregatorV3Abi,
      functionName: "decimals",
    }),
    client.readContract({
      address: feed,
      abi: aggregatorV3Abi,
      functionName: "latestRoundData",
    }),
  ]);
  const scale = 10 ** Number(decimals);
  const points: ChartPoint[] = [];

  const take = (answer: bigint, updatedAt: bigint) => {
    if (answer <= 0n) return;
    const t = Number(updatedAt);
    if (t <= 0) return;
    points.push({ time: t, value: Number(answer) / scale });
  };

  let [roundId, answer, , updatedAt] = latest;
  take(answer, updatedAt);

  let cursor = roundId;
  try {
    for (let i = 0; i < 16; i++) {
      const prev = prevRound(cursor);
      if (prev === null) break;
      const row = await client.readContract({
        address: feed,
        abi: aggregatorV3Abi,
        functionName: "getRoundData",
        args: [prev],
      });
      const [, ans, , ts] = row;
      take(ans, ts);
      if (Number(ts) < fromTs) break;
      cursor = prev;
    }
  } catch {
    // Keep rounds already collected — Robinhood may not expose Multicall3.
  }

  return uniqueTimes(points).filter((p) => p.time >= fromTs - 3_600);
}

type V3Meta = {
  token0: Address;
  dec0: number;
  dec1: number;
};

const v3MetaCache = new Map<string, V3Meta>();

async function v3Meta(client: PublicClient, pool: Address): Promise<V3Meta> {
  const hit = v3MetaCache.get(pool.toLowerCase());
  if (hit) return hit;
  const [token0, token1] = await Promise.all([
    client.readContract({
      address: pool,
      abi: uniswapV3PoolAbi,
      functionName: "token0",
    }),
    client.readContract({
      address: pool,
      abi: uniswapV3PoolAbi,
      functionName: "token1",
    }),
  ]);
  const [dec0, dec1] = await Promise.all([
    client.readContract({
      address: token0,
      abi: erc20Abi,
      functionName: "decimals",
    }),
    client.readContract({
      address: token1,
      abi: erc20Abi,
      functionName: "decimals",
    }),
  ]);
  const meta = { token0, dec0: Number(dec0), dec1: Number(dec1) };
  v3MetaCache.set(pool.toLowerCase(), meta);
  return meta;
}

async function fetchV3Samples(
  client: PublicClient,
  pool: Address,
  meta: V3Meta,
  window: BlockWindow,
  samples: number,
): Promise<ChartPoint[]> {
  const span = window.toBlock - window.fromBlock;
  const n = Math.max(2, samples);
  const blocks: bigint[] = [];
  for (let i = 0; i < n; i++) {
    blocks.push(window.fromBlock + (span * BigInt(i)) / BigInt(n - 1));
  }

  const quote = addresses.quote;
  const points: ChartPoint[] = [];
  const BATCH = 2;
  for (let i = 0; i < blocks.length; i += BATCH) {
    const slice = blocks.slice(i, i + BATCH);
    const rows = await Promise.all(
      slice.map(async (blockNumber) => {
        try {
          const slot = await client.readContract({
            address: pool,
            abi: uniswapV3PoolAbi,
            functionName: "slot0",
            blockNumber,
          });
          return { blockNumber, sqrt: slot[0] };
        } catch {
          return null;
        }
      }),
    );
    for (const row of rows) {
      if (!row) continue;
      points.push({
        time: blockTime(window, row.blockNumber),
        value: quotePerBase(row.sqrt, meta.token0, quote, meta.dec0, meta.dec1),
      });
    }
  }
  return uniqueTimes(points);
}

async function appendSpotNow(
  client: PublicClient,
  pool: Address,
  meta: V3Meta,
  points: ChartPoint[],
): Promise<ChartPoint[]> {
  try {
    const slot = await client.readContract({
      address: pool,
      abi: uniswapV3PoolAbi,
      functionName: "slot0",
    });
    return withLivePoint(
      points,
      quotePerBase(slot[0], meta.token0, addresses.quote, meta.dec0, meta.dec1),
    );
  } catch {
    return points;
  }
}

async function fetchCryptoOverlay(
  client: PublicClient,
  twapPool: Address,
  window: BlockWindow,
  range: ChartRange,
): Promise<ChartPoint[]> {
  const meta = await v3Meta(client, twapPool);
  const points = await fetchV3Samples(
    client,
    twapPool,
    meta,
    window,
    sampleCount(range),
  );
  return appendSpotNow(client, twapPool, meta, points);
}

async function fetchOverlay(
  client: PublicClient,
  pool: PoolConfig,
  window: BlockWindow,
  range: ChartRange,
): Promise<{ points: ChartPoint[]; label: string }> {
  const src = overlaySource(pool);
  const label = overlayCaption(pool);
  try {
    switch (src.kind) {
      case "crypto":
        return {
          points: await fetchCryptoOverlay(client, src.twapPool, window, range),
          label,
        };
      case "stock":
        return {
          points: await fetchChainlink(client, src.chainlinkFeed, window.fromTs),
          label,
        };
      case "none":
        return { points: [], label };
      default: {
        const _never: never = src;
        return _never;
      }
    }
  } catch {
    return { points: [], label };
  }
}

export async function fetchPoolChart(
  client: PublicClient,
  pool: PoolConfig,
  riskAddr: Address,
  range: ChartRange,
): Promise<PoolChartData> {
  const window = await windowBlocks(client, rangeLookbackSec(range));
  const [markR, overlayR] = await Promise.allSettled([
    fetchMarked(client, riskAddr, window, range),
    fetchOverlay(client, pool, window, range),
  ]);
  const marked = markR.status === "fulfilled" ? markR.value : { mark: [], oracle: [] };
  const ext = overlayR.status === "fulfilled" ? overlayR.value : undefined;
  return withOracleFallback(pool, marked, ext);
}

/**
 * Overlay line: the pool's own source (Chainlink feed, v3 spot) when it has points, else the
 * oracle prints recorded in `Marked` (Data Streams pools have no on-chain history feed).
 */
function withOracleFallback(
  pool: PoolConfig,
  marked: MarkedSeries,
  ext: { points: ChartPoint[]; label: string } | undefined,
): PoolChartData {
  if (ext && ext.points.length > 0) {
    return { mark: marked.mark, overlay: ext.points, overlayLabel: ext.label };
  }
  return {
    mark: marked.mark,
    overlay: marked.oracle,
    overlayLabel: marked.oracle.length > 0 ? `${pool.underlying} oracle` : overlayCaption(pool),
  };
}

export function usePoolChart(
  pool: PoolConfig,
  riskAddr: Address | undefined,
  range: ChartRange,
) {
  const client = usePublicClient();
  const windowQ = useQuery({
    queryKey: ["chart-window", range],
    queryFn: () => windowBlocks(client!, rangeLookbackSec(range)),
    enabled: !!client,
    staleTime: 15_000,
    retryDelay: (n) => Math.min(1500 * 2 ** n, 8000),
    placeholderData: keepPreviousData,
  });
  const window = windowQ.data;

  const overlayQ = useQuery({
    queryKey: [
      "chart-overlay",
      pool.id,
      range,
      window?.fromBlock.toString(),
      window?.toBlock.toString(),
    ],
    queryFn: () => fetchOverlay(client!, pool, window!, range),
    enabled: !!client && !!window,
    staleTime: 20_000,
    placeholderData: keepPreviousData,
    retry: 1,
  });

  const markQ = useQuery({
    queryKey: [
      "chart-mark-v2",
      pool.id,
      range,
      riskAddr,
      window?.fromBlock.toString(),
      window?.toBlock.toString(),
    ],
    queryFn: () => fetchMarked(client!, riskAddr!, window!, range),
    enabled:
      !!client &&
      !!riskAddr &&
      !!window &&
      (overlayQ.isSuccess || overlayQ.isError),
    staleTime: 20_000,
    placeholderData: keepPreviousData,
    retry: 1,
  });

  const overlay = overlayQ.data;
  const data: PoolChartData | undefined =
    markQ.data !== undefined || overlay !== undefined
      ? withOracleFallback(pool, markQ.data ?? { mark: [], oracle: [] }, overlay)
      : undefined;

  return {
    data,
    isFetching:
      windowQ.isFetching || markQ.isFetching || overlayQ.isFetching,
    isError: windowQ.isError || (markQ.isError && overlayQ.isError),
  };
}
