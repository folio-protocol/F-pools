import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  useAccount,
  useConnect,
  useDisconnect,
  usePublicClient,
  useReadContract,
  useSwitchChain,
  useWaitForTransactionReceipt,
  useWriteContract,
} from "wagmi";
import { formatUnits, isAddress, parseUnits, zeroAddress } from "viem";
import {
  erc20Abi,
  permit2Abi,
  fPoolsHookAbi,
  fPoolsLensAbi,
  riskManagerAbi,
  universalRouterAbi,
  v4SwapRouterAbi,
} from "./abis";
import {
  addresses,
  buildPoolKey,
  formatCapacity,
  formatLeverage,
  formatWadUsd,
  MAX_UINT160,
  MAX_UINT48,
  PERMIT2_ADDRESS,
  robinhoodChain,
  zeroForOneBuySynth,
  zeroForOneSellSynth,
} from "./config";
import {
  seriesDelta,
  usePoolChart,
  wadToFloat,
  withLivePoint,
  defaultChartRange,
  type ChartRange,
} from "./chartData";
import { lensHealth, shortLeverage } from "./lens";
import type { Health } from "./lensTypes";
import { CreatePage } from "./Create";
import { useFactoryPools } from "./factoryPools";
import { Home } from "./Home";
import { MarkChart } from "./MarkChart";
import { chartOverlayColor, getPool, mergeCatalog, tokenTint, type PoolConfig } from "./pools";
import { buildV4SwapExecuteArgs } from "./swapV4";
import { TokenMark } from "./TokenMark";

type Tab = "trade" | "lp" | "pool";

function short(addr: string) {
  return `${addr.slice(0, 6)}…${addr.slice(-4)}`;
}

function formatAmt(
  value: bigint | undefined,
  decimals: number,
  maxFrac = 6,
): string {
  if (value === undefined) return "—";
  const raw = formatUnits(value, decimals);
  const [whole, frac = ""] = raw.split(".");
  if (!frac || maxFrac <= 0) return whole;
  const cut = frac.slice(0, maxFrac).replace(/0+$/, "");
  return cut ? `${whole}.${cut}` : whole;
}

function parseHash(
  hash: string,
): { page: "home" } | { page: "create" } | { page: "pool"; id: string } {
  const raw = hash.replace(/^#/, "") || "/";
  const parts = raw.split("/").filter(Boolean);
  if (parts[0] === "create") return { page: "create" };
  if (parts[0] === "pool" && parts[1]) return { page: "pool", id: parts[1] };
  return { page: "home" };
}

function useHashRoute() {
  const [hash, setHash] = useState(
    typeof window === "undefined" ? "" : window.location.hash,
  );
  useEffect(() => {
    const onHash = () => setHash(window.location.hash);
    window.addEventListener("hashchange", onHash);
    return () => window.removeEventListener("hashchange", onHash);
  }, []);
  return parseHash(hash);
}

export function App() {
  const route = useHashRoute();
  const { address, chainId, isConnected } = useAccount();
  const { connect, connectors, isPending: connectPending } = useConnect();
  const { disconnect } = useDisconnect();
  const { switchChain } = useSwitchChain();
  const wrongChain = isConnected && chainId !== robinhoodChain.id;

  const openPools = useFactoryPools();
  const catalog = useMemo(() => mergeCatalog(openPools), [openPools]);
  const pool = route.page === "pool" ? getPool(route.id, catalog) : undefined;

  useEffect(() => {
    if (route.page === "pool" && pool) {
      document.title = `${pool.symbol} · Folio`;
      return;
    }
    if (route.page === "create") {
      document.title = "Open a pool · Folio";
      return;
    }
    document.title = "Explore · Folio";
  }, [pool, route.page]);

  return (
    <div className="app">
      <div className="blobs" aria-hidden>
        <div className="blob b1" />
        <div className="blob b2" />
        <div className="blob b3" />
      </div>

      <header className="nav">
        <div className="nav-inner">
          <a className="brand" href="#/" aria-label="Folio">
            <img className="brand-wordmark" src="/logos/folio-wordmark.svg" alt="Folio" />
          </a>
          <nav className="nav-links" aria-label="Primary">
            <a className={route.page === "home" ? "is-active" : ""} href="#/">
              Explore
            </a>
            <a
              className={route.page === "create" ? "is-active" : ""}
              href="#/create"
            >
              Create
            </a>
            {route.page === "pool" && pool && (
              <span className="nav-current">{pool.symbol}</span>
            )}
          </nav>
          <div className="nav-right">
            {isConnected ? (
              <>
                {wrongChain && (
                  <button
                    type="button"
                    className="warn-btn"
                    onClick={() => switchChain({ chainId: robinhoodChain.id })}
                  >
                    Switch network
                  </button>
                )}
                <button type="button" className="ghost" onClick={() => disconnect()}>
                  {address ? short(address) : "Connected"}
                </button>
              </>
            ) : (
              <button
                type="button"
                className="primary connect"
                disabled={connectPending}
                onClick={() => connect({ connector: connectors[0] })}
              >
                Connect<span className="connect-rest"> wallet</span>
              </button>
            )}
          </div>
        </div>
      </header>

      <main>
        {route.page === "home" && <Home pools={catalog} />}
        {route.page === "create" && (
          <CreatePage
            disabled={!isConnected || wrongChain}
            onCreated={() => undefined}
          />
        )}
        {route.page === "pool" && !pool && (
          <p className="err">
            Unknown market. <a href="#/">Back to Explore</a>.
          </p>
        )}
        {route.page === "pool" && pool && (
          <PoolScreen
            key={pool.id}
            pool={pool}
            disabled={!isConnected || wrongChain}
          />
        )}
      </main>

      <footer className="site-foot">
        <p>
          Launch and trade leveraged markets on Robinhood Chain.
        </p>
      </footer>
    </div>
  );
}

function PoolScreen({ pool, disabled }: { pool: PoolConfig; disabled: boolean }) {
  const { address } = useAccount();
  const [tab, setTab] = useState<Tab>(pool.status === "legacy" ? "lp" : "trade");

  const poolKey = useMemo(() => buildPoolKey(pool), [pool]);

  const {
    data: health,
    refetch: refetchHealth,
    isFetching: healthLoading,
    isError: healthError,
    error: healthErr,
  } = useReadContract({
    address: addresses.lens,
    abi: fPoolsLensAbi,
    functionName: "poolHealth",
    args: [pool.hook],
    query: { select: lensHealth },
  });

  const { data: quoteDecimals } = useReadContract({
    address: addresses.quote,
    abi: erc20Abi,
    functionName: "decimals",
  });

  const { data: synthSymbol } = useReadContract({
    address: pool.synth,
    abi: erc20Abi,
    functionName: "symbol",
  });
  // Re-strikes (splits) so far. Older synths have no `epoch()`: the row is hidden.
  const { data: restrikes } = useReadContract({
    address: pool.synth,
    abi: [{ type: "function", name: "epoch", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] }] as const,
    functionName: "epoch",
    query: { retry: false },
  });

  const { data: quoteBalance, refetch: refetchQuoteBal } = useReadContract({
    address: addresses.quote,
    abi: erc20Abi,
    functionName: "balanceOf",
    args: address ? [address] : undefined,
    query: { enabled: !!address },
  });

  const { data: synthBalance, refetch: refetchSynthBal } = useReadContract({
    address: pool.synth,
    abi: erc20Abi,
    functionName: "balanceOf",
    args: address ? [address] : undefined,
    query: { enabled: !!address },
  });

  const { data: lpShares, refetch: refetchLp } = useReadContract({
    address: pool.hook,
    abi: fPoolsHookAbi,
    functionName: "lpShares",
    args: address ? [address] : undefined,
    query: { enabled: !!address },
  });

  const { data: riskAddr } = useReadContract({
    address: pool.hook,
    abi: fPoolsHookAbi,
    functionName: "risk",
  });

  const { data: lastOracle, refetch: refetchOracle } = useReadContract({
    address: riskAddr,
    abi: riskManagerAbi,
    functionName: "lastOraclePrice",
    query: { enabled: !!riskAddr },
  });

  const refreshAll = useCallback(() => {
    void refetchHealth();
    void refetchQuoteBal();
    void refetchSynthBal();
    void refetchLp();
    void refetchOracle();
  }, [refetchHealth, refetchLp, refetchOracle, refetchQuoteBal, refetchSynthBal]);

  return (
    <div className="market">
      <a className="back" href="#/">
        ← Explore
      </a>

      {tab !== "trade" && (
      <div className="market-hero">
        <TokenMark
          label={pool.underlying}
          tint={tokenTint(pool.underlying)}
          size="lg"
        />
        <div className="market-hero-copy">
          <p className="eyebrow">{pool.maxLeverage ?? 5}× USDG · Robinhood Chain</p>
          <h1>{pool.name}</h1>
          <p className="explore-copy">
            {pool.underlying} perpetual long, settled in USDG. Trade the token,
            back the book, or check how much room is left.
          </p>
        </div>
      </div>
      )}

      {pool.status === "legacy" && (
        <p className="banner warn-banner">
          {pool.note ?? "Legacy pool."} Use LP to withdraw backing. Prefer the
          new market for fresh trades.
        </p>
      )}

      <div className="tabs-row">
        <div className="tabs">
          {(["pool", "trade", "lp"] as const).map((t) => (
            <button
              key={t}
              type="button"
              className={tab === t ? "active" : ""}
              onClick={() => setTab(t)}
            >
              {t === "pool" ? "Pool" : t === "trade" ? "Trade" : "LP"}
            </button>
          ))}
        </div>
        <button type="button" className="ghost" onClick={refreshAll}>
          Refresh
        </button>
      </div>

      <div className={`market-layout ${tab === "trade" ? "swap-layout" : ""}`}>
        {tab === "trade" && (
          <PriceBoard
            pool={pool}
            riskAddr={riskAddr}
            health={health}
            lastOracle={lastOracle}
            loading={healthLoading && !health}
            error={healthError}
            errorMessage={healthErr?.message}
            disabled={disabled}
            onSync={refreshAll}
          />
        )}
        <div className="market-main">
          {tab === "pool" && (
            <section className="card">
              <h2>Contracts</h2>
              <p className="muted">
                Hook {short(pool.hook)} · Synth {short(pool.synth)}
              </p>
              <p className="muted">
                Universal Router {short(addresses.universalRouter)}
              </p>
              <p className="muted">
                {pool.note ??
                  "Your wallet submits every swap. Size small on this test frontend."}
              </p>
            </section>
          )}

          {tab === "trade" && (
            <TradePanel
              pool={pool}
              poolKey={poolKey}
              quoteDecimals={quoteDecimals ?? 6}
              synthLabel={synthSymbol ?? pool.symbol}
              quoteBal={quoteBalance}
              synthBal={synthBalance}
              leverage={health?.[1]}
              disabled={disabled}
              onDone={refreshAll}
            />
          )}

          {tab === "lp" && (
            <LpPanel
              pool={pool}
              quoteDecimals={quoteDecimals ?? 6}
              lpShares={lpShares}
              quoteBal={quoteBalance}
              disabled={disabled}
              onDone={refreshAll}
            />
          )}
        </div>

        {tab !== "trade" && (
          <aside className="market-aside">
          <section className="card health-card">
            <h2>Pool health</h2>
            {healthLoading && !health && (
              <p className="muted">Loading pool data from chain…</p>
            )}
            {healthError && (
              <p className="err">
                Could not read hook at {short(pool.hook)}.
                {healthErr?.message
                  ? ` (${healthErr.message.split("\n")[0]})`
                  : ""}
              </p>
            )}
            {health && (
              <dl className="stat-grid">
                <dt>{pool.underlying} (oracle)</dt>
                <dd>
                  {lastOracle !== undefined
                    ? `$${formatWadUsd(lastOracle, 4)}`
                    : "—"}
                </dd>
                <dt>{pool.symbol} mark</dt>
                <dd>${formatWadUsd(health[0], 4)}</dd>
                <dt>Long leverage</dt>
                <dd>{formatLeverage(health[1])}</dd>
                <dt>Short (LP) leverage</dt>
                <dd>{fmtShortLev(health)}</dd>
                <dt>LP equity</dt>
                <dd>${formatWadUsd(health[2])}</dd>
                <dt>Trader claim</dt>
                <dd>${formatWadUsd(health[3])}</dd>
                <dt>Capacity</dt>
                <dd>{formatCapacity(health[4])}</dd>
                <dt>New longs</dt>
                <dd>{health[5] ? "Paused" : "Open"}</dd>
                {restrikes !== undefined && (
                  <>
                    <dt title="When the mark falls below 1/100 or rises above 100x its strike, it resets to the oracle price and every balance is scaled by the same factor (fewer tokens after a crash, more after a run-up). Value is unchanged.">
                      Re-strikes
                    </dt>
                    <dd>{restrikes.toString()}</dd>
                  </>
                )}
              </dl>
            )}
            <SyncButton
              hook={pool.hook}
              disabled={disabled}
              onDone={refreshAll}
            />
          </section>
        </aside>
        )}
      </div>
    </div>
  );
}

function formatChartDelta(abs: number, pct: number): string {
  const mag = Math.abs(abs);
  const dollars = mag >= 1 ? mag.toFixed(2) : mag.toFixed(4);
  const sign = abs >= 0 ? "+" : "-";
  return `${sign}$${dollars} (${sign}${Math.abs(pct).toFixed(2)}%)`;
}

function PriceBoard({
  pool,
  riskAddr,
  health,
  lastOracle,
  loading,
  error,
  errorMessage,
  disabled,
  onSync,
}: {
  pool: PoolConfig;
  riskAddr: `0x${string}` | undefined;
  health:
    | Health
    | undefined;
  lastOracle: bigint | undefined;
  loading: boolean;
  error: boolean;
  errorMessage: string | undefined;
  disabled: boolean;
  onSync: () => void;
}) {
  const [range, setRange] = useState<ChartRange>(() => defaultChartRange(pool));
  const chart = usePoolChart(pool, riskAddr, range);
  const liveMark = health ? wadToFloat(health[0]) : undefined;
  const mark = withLivePoint(chart.data?.mark ?? [], liveMark);
  const overlay = withLivePoint(
    chart.data?.overlay ?? [],
    lastOracle !== undefined ? wadToFloat(lastOracle) : undefined,
  );
  const delta = seriesDelta(mark);
  const overlayColor = chartOverlayColor(pool.underlying);

  return (
    <section className="price-board">
      <div className="price-id">
        <TokenMark
          label={pool.underlying}
          tint={tokenTint(pool.underlying)}
          size="md"
        />
        <div>
          <div className="price-name">{pool.name}</div>
          <div className="muted">
            {pool.underlying} · {short(pool.synth)}
          </div>
        </div>
      </div>
      <div className="price-now">
        {health ? `$${formatWadUsd(health[0], 4)}` : loading ? "…" : "—"}
      </div>
      {delta && (
        <p className={`price-delta ${delta.abs >= 0 ? "up" : "down"}`}>
          {formatChartDelta(delta.abs, delta.pct)}
        </p>
      )}
      <p className="muted price-sub">
        {lastOracle !== undefined
          ? `${pool.underlying} oracle $${formatWadUsd(lastOracle, 4)}`
          : "Mark from the pool"}
      </p>
      <MarkChart
        mark={mark}
        overlay={overlay}
        overlayLabel={chart.data?.overlayLabel ?? ""}
        overlayColor={overlayColor}
        range={range}
        onRange={setRange}
        loading={chart.isFetching}
        error={chart.isError}
      />
      {error && (
        <p className="err">
          Could not read hook at {short(pool.hook)}.
          {errorMessage ? ` (${errorMessage.split("\n")[0]})` : ""}
        </p>
      )}
      {health && (
        <dl className="stat-grid">
          <dt>LP equity</dt>
          <dd>${formatWadUsd(health[2])}</dd>
          <dt>Trader claim</dt>
          <dd>${formatWadUsd(health[3])}</dd>
          <dt>Long leverage</dt>
          <dd>{formatLeverage(health[1])}</dd>
          <dt>Short (LP) leverage</dt>
          <dd>{fmtShortLev(health)}</dd>
          <dt>Capacity</dt>
          <dd>{formatCapacity(health[4])}</dd>
          <dt>New longs</dt>
          <dd>{health[5] ? "Paused" : "Open"}</dd>
        </dl>
      )}
      <SyncButton hook={pool.hook} disabled={disabled} onDone={onSync} />
    </section>
  );
}

function SyncButton({
  hook,
  disabled,
  onDone,
}: {
  hook: PoolConfig["hook"];
  disabled: boolean;
  onDone: () => void;
}) {
  const { writeContract, data: hash, isPending, error } = useWriteContract();
  const { isSuccess } = useWaitForTransactionReceipt({ hash });

  useEffect(() => {
    if (isSuccess) onDone();
  }, [isSuccess, onDone]);

  return (
    <div style={{ marginTop: "0.75rem" }}>
      <button
        type="button"
        disabled={disabled || isPending}
        onClick={() =>
          writeContract({
            address: hook,
            abi: fPoolsHookAbi,
            functionName: "sync",
          })
        }
      >
        {isPending ? "Syncing…" : "Sync oracle mark"}
      </button>
      {error && <p className="err">{error.message.split("\n")[0]}</p>}
      {isSuccess && <p className="ok">Mark updated</p>}
    </div>
  );
}

function TradePanel(props: {
  pool: PoolConfig;
  poolKey: ReturnType<typeof buildPoolKey>;
  quoteDecimals: number;
  synthLabel: string;
  quoteBal: bigint | undefined;
  synthBal: bigint | undefined;
  leverage: bigint | undefined;
  disabled: boolean;
  onDone: () => void;
}) {
  const { address } = useAccount();
  const [side, setSide] = useState<"buy" | "sell">("buy");
  const [amount, setAmount] = useState("");
  // Max slippage in bps. The mark moves ~L x the oracle move, so a 500x pool can drift several
  // percent between quote and inclusion; 1% only suits low-leverage pools.
  const [slipBps, setSlipBps] = useState(() => ((props.pool.maxLeverage ?? 5) > 20 ? 1000 : 100));
  const useV4SwapRouter =
    isAddress(addresses.v4SwapRouter) && addresses.v4SwapRouter !== zeroAddress;
  const routerOk =
    useV4SwapRouter ||
    (isAddress(addresses.universalRouter) &&
      addresses.universalRouter !== zeroAddress);
  const swapRouterAddress = useV4SwapRouter
    ? addresses.v4SwapRouter
    : addresses.universalRouter;

  const quoteDec = props.quoteDecimals;
  const amountParsed = useMemo(() => {
    try {
      if (!amount) return 0n;
      return side === "buy"
        ? parseUnits(amount, quoteDec)
        : parseUnits(amount, 18);
    } catch {
      return 0n;
    }
  }, [amount, quoteDec, side]);

  const { data: previewBuy } = useReadContract({
    address: addresses.lens,
    abi: fPoolsLensAbi,
    functionName: "previewBuy",
    args: [props.pool.hook, amountParsed],
    query: { enabled: side === "buy" && amountParsed > 0n },
  });

  const { data: previewSell } = useReadContract({
    address: addresses.lens,
    abi: fPoolsLensAbi,
    functionName: "previewSell",
    args: [props.pool.hook, amountParsed],
    query: { enabled: side === "sell" && amountParsed > 0n },
  });

  const { data: buyImpact } = useReadContract({
    address: addresses.lens,
    abi: fPoolsLensAbi,
    functionName: "previewBuyImpact",
    args: [props.pool.hook, amountParsed],
    query: { enabled: side === "buy" && amountParsed > 0n },
  });

  const oneSynth = 10n ** 18n;
  const { data: usdgForOneSynth } = useReadContract({
    address: addresses.lens,
    abi: fPoolsLensAbi,
    functionName: "previewSell",
    args: [props.pool.hook, oneSynth],
    query: { enabled: routerOk },
  });

  const tokenIn = side === "buy" ? addresses.quote : props.pool.synth;
  const tokenOut = side === "buy" ? props.pool.synth : addresses.quote;

  const { data: routerAllowance, refetch: refetchRouterAllowance } =
    useReadContract({
      address: tokenIn,
      abi: erc20Abi,
      functionName: "allowance",
      args:
        address && amountParsed > 0n && useV4SwapRouter
          ? [address, swapRouterAddress]
          : undefined,
      query: { enabled: !!address && amountParsed > 0n && useV4SwapRouter },
    });

  const { data: erc20ToPermit2, refetch: refetchErc20Permit2 } = useReadContract(
    {
      address: tokenIn,
      abi: erc20Abi,
      functionName: "allowance",
      args: address && amountParsed > 0n ? [address, PERMIT2_ADDRESS] : undefined,
      query: {
        enabled: !!address && amountParsed > 0n && routerOk && !useV4SwapRouter,
      },
    },
  );

  const { data: permit2Allowance, refetch: refetchPermit2 } = useReadContract({
    address: PERMIT2_ADDRESS,
    abi: permit2Abi,
    functionName: "allowance",
    args:
      address && amountParsed > 0n
        ? [address, tokenIn, addresses.universalRouter]
        : undefined,
    query: {
      enabled: !!address && amountParsed > 0n && routerOk && !useV4SwapRouter,
    },
  });

  const { writeContract, data: hash, isPending: isSigning, error: sendError } = usePaddedWrite();
  const {
    isSuccess,
    isLoading: isConfirming,
    error: receiptError,
  } = useWaitForTransactionReceipt({ hash, query: { retry: false } });
  // A mined-but-reverted tx shows up as a receipt error, not a send error.
  const error = sendError ?? receiptError;
  // Busy from wallet prompt until the receipt lands, so the button never falls back to
  // "Approve" while an approval is already on its way.
  const isPending = isSigning || isConfirming;

  // Re-scan allowances and balances once per confirmed tx (not on every re-render).
  const handledHash = useRef<string | undefined>(undefined);
  const { onDone } = props;
  useEffect(() => {
    if (!isSuccess || !hash || handledHash.current === hash) return;
    handledHash.current = hash;
    onDone();
    void refetchRouterAllowance();
    void refetchErc20Permit2();
    void refetchPermit2();
  }, [isSuccess, hash, onDone, refetchErc20Permit2, refetchPermit2, refetchRouterAllowance]);

  const busyLabel = isSigning ? "Confirm in wallet…" : "Confirming…";

  const permit2ExpirationOk =
    permit2Allowance !== undefined &&
    BigInt(permit2Allowance[1]) > BigInt(Math.floor(Date.now() / 1000));

  const needsRouterApprove =
    useV4SwapRouter &&
    amountParsed > 0n &&
    (routerAllowance === undefined || routerAllowance < amountParsed);

  const needsErc20Permit2 =
    !useV4SwapRouter &&
    routerOk &&
    amountParsed > 0n &&
    (erc20ToPermit2 === undefined || erc20ToPermit2 < amountParsed);

  const needsPermit2Router =
    !useV4SwapRouter &&
    routerOk &&
    amountParsed > 0n &&
    !needsErc20Permit2 &&
    (permit2Allowance === undefined ||
      permit2Allowance[0] < amountParsed ||
      !permit2ExpirationOk);

  const keep = BigInt(10_000 - slipBps);
  const minOut =
    side === "buy"
      ? previewBuy
        ? (previewBuy * keep) / 10_000n
        : 0n
      : previewSell
        ? (previewSell * keep) / 10_000n
        : 0n;

  const insufficientQuote =
    side === "buy" &&
    amountParsed > 0n &&
    props.quoteBal !== undefined &&
    amountParsed > props.quoteBal;

  const insufficientSynth =
    side === "sell" &&
    amountParsed > 0n &&
    props.synthBal !== undefined &&
    amountParsed > props.synthBal;

  function approveRouter() {
    writeContract({
      address: tokenIn,
      abi: erc20Abi,
      functionName: "approve",
      args: [swapRouterAddress, MAX_UINT160],
    });
  }

  function approveErc20ToPermit2() {
    writeContract({
      address: tokenIn,
      abi: erc20Abi,
      functionName: "approve",
      args: [PERMIT2_ADDRESS, MAX_UINT160],
    });
  }

  function approvePermit2ForRouter() {
    const expiration = Number(MAX_UINT48);
    writeContract({
      address: PERMIT2_ADDRESS,
      abi: permit2Abi,
      functionName: "approve",
      args: [tokenIn, addresses.universalRouter, MAX_UINT160, expiration],
    });
  }

  function swap() {
    if (!address) return;
    const zeroForOne =
      side === "buy"
        ? zeroForOneBuySynth(props.pool)
        : zeroForOneSellSynth(props.pool);
    if (useV4SwapRouter) {
      writeContract({
        address: swapRouterAddress,
        abi: v4SwapRouterAbi,
        functionName: "swapExactTokensForTokens",
        args: [
          amountParsed,
          minOut,
          zeroForOne,
          props.poolKey,
          "0x",
          address,
          BigInt(Math.floor(Date.now() / 1000) + 1200),
        ],
      });
      return;
    }
    const { commands, inputs, deadline } = buildV4SwapExecuteArgs({
      poolKey: props.poolKey,
      zeroForOne,
      amountIn: amountParsed,
      amountOutMinimum: minOut,
      tokenIn,
      tokenOut,
    });
    writeContract({
      address: addresses.universalRouter,
      abi: universalRouterAbi,
      functionName: "execute",
      args: [commands, [...inputs], deadline],
    });
  }

  const payBal = side === "buy" ? props.quoteBal : props.synthBal;
  const payDec = side === "buy" ? quoteDec : 18;
  const recvOut = side === "buy" ? previewBuy : previewSell;
  const recvDec = side === "buy" ? 18 : quoteDec;
  const synthChip =
    props.synthLabel.length > 8 ? props.pool.underlying : props.synthLabel;
  const paySymbol = side === "buy" ? "USDG" : synthChip;
  const recvSymbol = side === "buy" ? synthChip : "USDG";
  const payMark = side === "buy" ? "$" : props.pool.underlying;
  const recvMark = side === "buy" ? props.pool.underlying : "$";
  const payTint = side === "buy" ? "#5cdf86" : tokenTint(props.pool.underlying);
  const recvTint = side === "buy" ? tokenTint(props.pool.underlying) : "#5cdf86";
  const payUsd =
    side === "buy"
      ? amount && !Number.isNaN(Number(amount))
        ? `$${Number(amount).toFixed(2)}`
        : "$0"
      : previewSell !== undefined
        ? `$${formatAmt(previewSell, quoteDec, 2)}`
        : "$0";
  const recvUsd = payUsd;

  function flip() {
    if (side === "buy") {
      setSide("sell");
      setAmount(previewBuy !== undefined ? formatUnits(previewBuy, 18) : "");
    } else {
      setSide("buy");
      setAmount(
        previewSell !== undefined ? formatUnits(previewSell, quoteDec) : "",
      );
    }
  }

  let ctaLabel = "Enter an amount";
  let ctaDisabled = true;
  let ctaAction: (() => void) | undefined;
  if (props.disabled && !address) {
    ctaLabel = "Connect wallet";
  } else if (props.disabled) {
    ctaLabel = "Switch network";
  } else if (!routerOk) {
    ctaLabel = "Router not set";
  } else if (insufficientQuote) {
    ctaLabel = "Insufficient USDG";
  } else if (insufficientSynth) {
    ctaLabel = `Insufficient ${props.synthLabel}`;
  } else if (amountParsed === 0n) {
    ctaLabel = "Enter an amount";
  } else if (needsRouterApprove) {
    ctaLabel = isPending ? busyLabel : "Approve USDG";
    ctaDisabled = isPending;
    ctaAction = approveRouter;
  } else if (needsErc20Permit2) {
    ctaLabel = isPending ? busyLabel : `Approve ${paySymbol} (1/2)`;
    ctaDisabled = isPending;
    ctaAction = approveErc20ToPermit2;
  } else if (needsPermit2Router) {
    ctaLabel = isPending ? busyLabel : `Allow router for ${paySymbol} (2/2)`;
    ctaDisabled = isPending;
    ctaAction = approvePermit2ForRouter;
  } else {
    ctaLabel = isPending
      ? busyLabel
      : side === "buy"
        ? `Buy ${props.synthLabel}`
        : `Sell ${props.synthLabel}`;
    ctaDisabled = isPending;
    ctaAction = swap;
  }

  return (
    <section className="card swap-card">
      <div className="swap-tabs">
        <span className="swap-tab is-on">Swap</span>
      </div>

      <div className="swap-stack">
        <div className="swap-leg">
          <div className="swap-leg-kicker">Sell</div>
          <div className="swap-leg-row">
            <input
              id="trade-amt"
              className="swap-amt"
              inputMode="decimal"
              placeholder="0"
              value={amount}
              onChange={(e) => setAmount(e.target.value)}
            />
            <div className="token-chip">
              <TokenMark label={payMark} tint={payTint} size="xs" />
              <span>{paySymbol}</span>
            </div>
          </div>
          <div className="swap-leg-meta">
            <span>{payUsd}</span>
            <span>
              {formatAmt(payBal, payDec)} {paySymbol}
              {payBal !== undefined && payBal > 0n && (
                <button
                  type="button"
                  className="max"
                  onClick={() => setAmount(formatUnits(payBal, payDec))}
                >
                  Max
                </button>
              )}
            </span>
          </div>
        </div>

        <button
          type="button"
          className="swap-flip"
          aria-label="Switch tokens"
          onClick={flip}
        >
          <svg width="16" height="16" viewBox="0 0 24 24" fill="none" aria-hidden>
            <path
              d="M12 5v14M8.5 15.5 12 19l3.5-3.5"
              stroke="currentColor"
              strokeWidth="1.8"
              strokeLinecap="round"
              strokeLinejoin="round"
            />
          </svg>
        </button>

        <div className="swap-leg">
          <div className="swap-leg-kicker">Buy</div>
          <div className="swap-leg-row">
            <div className="swap-amt swap-amt-out">
              {amountParsed > 0n && recvOut !== undefined
                ? formatAmt(recvOut, recvDec)
                : "0"}
            </div>
            <div className="token-chip">
              <TokenMark label={recvMark} tint={recvTint} size="xs" />
              <span>{recvSymbol}</span>
            </div>
          </div>
          <div className="swap-leg-meta">
            <span>{recvUsd}</span>
            <span>
              {formatAmt(
                side === "buy" ? props.synthBal : props.quoteBal,
                recvDec,
              )}{" "}
              {recvSymbol}
            </span>
          </div>
        </div>
      </div>

      {usdgForOneSynth !== undefined && (
        <p className="muted swap-rate">
          1 {props.synthLabel} ≈ {formatAmt(usdgForOneSynth, quoteDec, 6)} USDG
        </p>
      )}
      {side === "buy" && amountParsed > 0n && buyImpact !== undefined && (
        <>
          {buyImpact[2] > 0n && (
            <p className="muted swap-rate">
              Fee {(Number(buyImpact[2]) / 100).toFixed(2)}%
            </p>
          )}
          <p className="muted swap-rate">
            Long share of backing after buy:{" "}
            {(Number(buyImpact[1]) / 100).toFixed(1)}%
          </p>
        </>
      )}

      <div className="muted swap-rate slippage">
        Max slippage{" "}
        {[50, 100, 300, 1000, 2500].map((b) => (
          <button
            key={b}
            type="button"
            className={`chip ${slipBps === b ? "active" : ""}`}
            onClick={() => setSlipBps(b)}
          >
            {b / 100}%
          </button>
        ))}
      </div>

      <button
        type="button"
        className={`swap-cta ${ctaAction === swap ? (side === "buy" ? "is-buy" : "is-sell") : ""}`}
        disabled={ctaDisabled}
        onClick={ctaAction}
      >
        {ctaLabel}
      </button>

      {!routerOk && (
        <p className="err">Set <code>VITE_UNIVERSAL_ROUTER</code>.</p>
      )}
      {error && <p className="err">{error.message.split("\n")[0]}</p>}
      {isSuccess && <p className="ok">Swap submitted</p>}
    </section>
  );
}

function LpPanel(props: {
  pool: PoolConfig;
  quoteDecimals: number;
  lpShares: bigint | undefined;
  quoteBal: bigint | undefined;
  disabled: boolean;
  onDone: () => void;
}) {
  const { address } = useAccount();
  const [mode, setMode] = useState<"add" | "remove">("add");
  const [amount, setAmount] = useState("");

  const parsed = useMemo(() => {
    try {
      if (!amount) return 0n;
      return mode === "add"
        ? parseUnits(amount, props.quoteDecimals)
        : parseUnits(amount, 18);
    } catch {
      return 0n;
    }
  }, [amount, mode, props.quoteDecimals]);

  const { data: previewRemove } = useReadContract({
    address: addresses.lens,
    abi: fPoolsLensAbi,
    functionName: "previewRemoveBacking",
    args: [props.pool.hook, parsed],
    query: { enabled: mode === "remove" && parsed > 0n },
  });

  // Fee-enabled hooks only; V1 zero-fee hooks revert -> undefined -> hidden.
  const { data: mintFeeBps } = useReadContract({
    address: props.pool.hook,
    abi: fPoolsHookAbi,
    functionName: "mintFeeBps",
    query: { retry: false },
  });
  const { data: redeemFeeBps } = useReadContract({
    address: props.pool.hook,
    abi: fPoolsHookAbi,
    functionName: "redeemFeeBps",
    query: { retry: false },
  });

  const { data: allowance, refetch: refetchAllowance } = useReadContract({
    address: addresses.quote,
    abi: erc20Abi,
    functionName: "allowance",
    args:
      address && mode === "add" && parsed > 0n
        ? [address, props.pool.hook]
        : undefined,
    query: { enabled: !!address && mode === "add" && parsed > 0n },
  });

  const { writeContract, data: hash, isPending: isSigning, error: sendError } = usePaddedWrite();
  const {
    isSuccess,
    isLoading: isConfirming,
    error: receiptError,
  } = useWaitForTransactionReceipt({ hash, query: { retry: false } });
  // A mined-but-reverted tx shows up as a receipt error, not a send error.
  const error = sendError ?? receiptError;
  const isPending = isSigning || isConfirming;
  const busyLabel = isSigning ? "Confirm in wallet…" : "Confirming…";

  // Which tx is in flight: an approval keeps the typed amount, a deposit/withdraw clears it.
  const lastAction = useRef<"approve" | "submit">("submit");
  const handledHash = useRef<string | undefined>(undefined);
  const { onDone } = props;
  useEffect(() => {
    if (!isSuccess || !hash || handledHash.current === hash) return;
    handledHash.current = hash;
    onDone();
    void refetchAllowance();
    if (lastAction.current === "submit") setAmount("");
  }, [isSuccess, hash, onDone, refetchAllowance]);

  const needsApprove =
    mode === "add" && parsed > 0n && (allowance === undefined || allowance < parsed);

  function approve() {
    lastAction.current = "approve";
    writeContract({
      address: addresses.quote,
      abi: erc20Abi,
      functionName: "approve",
      args: [props.pool.hook, parsed],
    });
  }

  function submit() {
    lastAction.current = "submit";
    if (mode === "add") {
      writeContract({
        address: props.pool.hook,
        abi: fPoolsHookAbi,
        functionName: "addBacking",
        args: [parsed],
      });
    } else {
      writeContract({
        address: props.pool.hook,
        abi: fPoolsHookAbi,
        functionName: "removeBacking",
        args: [parsed],
      });
    }
  }

  return (
    <section className="card">
      <h2>Liquidity (backing)</h2>
      <p className="muted">
        Your LP shares:{" "}
        {props.lpShares !== undefined ? formatUnits(props.lpShares, 18) : "—"} ·
        USDG:{" "}
        {props.quoteBal !== undefined
          ? formatUnits(props.quoteBal, props.quoteDecimals)
          : "—"}
      </p>
      <div className="seg" style={{ marginBottom: "0.75rem" }}>
        <button
          type="button"
          className={mode === "add" ? "active" : ""}
          onClick={() => setMode("add")}
        >
          Add USDG
        </button>
        <button
          type="button"
          className={mode === "remove" ? "active" : ""}
          onClick={() => setMode("remove")}
        >
          Remove (shares)
        </button>
      </div>
      <label htmlFor="lp-amt">
        {mode === "add" ? "USDG amount" : "Share amount (18 dec)"}
      </label>
      <input
        id="lp-amt"
        inputMode="decimal"
        placeholder="0.0"
        value={amount}
        onChange={(e) => setAmount(e.target.value)}
      />
      {mode === "remove" && previewRemove !== undefined && (
        <p className="muted">
          ≈ {formatUnits(previewRemove, props.quoteDecimals)} USDG out
        </p>
      )}
      {mode === "add" && mintFeeBps !== undefined && mintFeeBps > 0 && (
        <p className="muted">
          Deposit fee {(mintFeeBps / 100).toFixed(2)}% (goes to the protocol; waived while the pool is empty)
        </p>
      )}
      {mode === "remove" && redeemFeeBps !== undefined && redeemFeeBps > 0 && (
        <p className="muted">
          Withdraw fee {(redeemFeeBps / 100).toFixed(2)}% (already included in the preview)
        </p>
      )}
      <div className="row">
        {needsApprove && (
          <button type="button" disabled={props.disabled || isPending} onClick={approve}>
            {isPending && lastAction.current === "approve" ? busyLabel : "Approve USDG"}
          </button>
        )}
        <button
          type="button"
          className="primary"
          disabled={props.disabled || isPending || parsed === 0n || needsApprove}
          onClick={submit}
        >
          {isPending && lastAction.current === "submit"
            ? busyLabel
            : mode === "add"
              ? "Add backing"
              : "Remove backing"}
        </button>
      </div>
      {error && <p className="err">{error.message.split("\n")[0]}</p>}
      {isSuccess && <p className="ok">Transaction confirmed</p>}
    </section>
  );
}

function fmtShortLev(h: Health): string {
  const v = shortLeverage(h);
  return v === undefined ? "—" : formatLeverage(v);
}

/**
 * `useWriteContract` with a padded gas limit. Swaps and LP actions can re-mark the pool when a
 * new oracle print lands between the wallet's estimate and inclusion, which costs more gas than
 * the estimate saw; MetaMask uses the bare estimate and the tx dies OutOfGas. Estimate here and
 * add 50%. If the estimate itself reverts, send without a limit so the wallet shows the error.
 */
function usePaddedWrite() {
  const w = useWriteContract();
  const client = usePublicClient();
  const { address } = useAccount();
  const { writeContract } = w;
  const write = useCallback(
    async (req: Parameters<typeof writeContract>[0]) => {
      let gas: bigint | undefined;
      try {
        // eslint-disable-next-line @typescript-eslint/no-explicit-any
        const est = await client!.estimateContractGas({ ...(req as any), account: address });
        gas = (est * 3n) / 2n;
      } catch {
        gas = undefined;
      }
      writeContract({ ...req, gas } as Parameters<typeof writeContract>[0]);
    },
    [client, address, writeContract],
  );
  return { ...w, writeContract: write };
}
