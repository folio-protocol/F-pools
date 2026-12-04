import { useEffect, useMemo, useRef, useState } from "react";
import { useReadContracts } from "wagmi";
import { fPoolsLensAbi } from "./abis";
import { addresses, formatLeverage, formatWadUsd } from "./config";
import { lensHealth, shortLeverage } from "./lens";
import type { Health } from "./lensTypes";
import { tokenTint, type PoolConfig } from "./pools";
import { TokenMark } from "./TokenMark";

type Filter = "all" | "live" | "legacy" | "open";

function poolHref(id: string) {
  return `#/pool/${id}`;
}

function filterLabel(id: Filter): string {
  switch (id) {
    case "all":
      return "All";
    case "live":
      return "Live";
    case "legacy":
      return "Legacy";
    case "open":
      return "Open";
    default: {
      const _never: never = id;
      return _never;
    }
  }
}

function PoolCard({
  pool,
  health,
  loading,
}: {
  pool: PoolConfig;
  health:
    | Health
    | undefined;
  loading: boolean;
}) {
  const legacy = pool.status === "legacy";
  const open = pool.origin === "open";
  return (
    <a className={`pool-card ${legacy ? "legacy" : ""}`} href={poolHref(pool.id)}>
      <div className="pool-card-media">
        <TokenMark label={pool.underlying} tint={tokenTint(pool.underlying)} size="lg" />
        <span className={`badge ${legacy ? "warn" : "ok"}`}>
          {legacy ? "Legacy" : open ? "Open" : "Live"}
        </span>
      </div>
      <div className="pool-card-body">
        <div className="pool-card-top">
          <div>
            <h2>{pool.name}</h2>
            <div className="sub">{pool.underlying} · {pool.maxLeverage ?? 5}× USDG</div>
          </div>
        </div>
        {loading && !health && <p className="muted">Loading mark…</p>}
        {health && (
          <dl className="stat-grid">
            <dt>{pool.symbol} mark</dt>
            <dd>${formatWadUsd(health[0], 4)}</dd>
            <dt>Long / short lev</dt>
            <dd>
              {formatLeverage(health[1])} / {(() => {
                const s = shortLeverage(health);
                return s === undefined ? "—" : formatLeverage(s);
              })()}
            </dd>
            <dt>Backing</dt>
            <dd>${formatWadUsd(health[2])}</dd>
            <dt>Open interest</dt>
            <dd>${formatWadUsd(health[3])}</dd>
          </dl>
        )}
        {pool.note && <p className="muted pool-card-note">{pool.note}</p>}
      </div>
    </a>
  );
}

export function Home({ pools }: { pools: PoolConfig[] }) {
  const [filter, setFilter] = useState<Filter>("all");
  const [query, setQuery] = useState("");
  const searchRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
        e.preventDefault();
        searchRef.current?.focus();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  const { data, isFetching } = useReadContracts({
    contracts: pools.map((p) => ({
      address: addresses.lens,
      abi: fPoolsLensAbi,
      functionName: "poolHealth" as const,
      args: [p.hook] as const,
    })),
    allowFailure: true,
  });

  const visible = useMemo(() => {
    const q = query.trim().toLowerCase();
    return pools.filter((pool) => {
      if (filter === "live" && (pool.status !== "active" || pool.origin === "open")) {
        return false;
      }
      if (filter === "legacy" && pool.status !== "legacy") return false;
      if (filter === "open" && pool.origin !== "open") return false;
      if (!q) return true;
      return (
        pool.name.toLowerCase().includes(q) ||
        pool.symbol.toLowerCase().includes(q) ||
        pool.underlying.toLowerCase().includes(q)
      );
    });
  }, [filter, pools, query]);

  return (
    <section className="explore">
      <div className="explore-head">
        <div className="explore-head-main">
          <p className="eyebrow">Markets</p>
          <h1>Explore</h1>
          <p className="explore-copy">
            Leveraged markets marking on Robinhood Chain. Trade a 5×, back the
            book, or open your own perp.
          </p>
        </div>
        <div className="explore-head-actions">
          <a className="primary create-link" href="#/create">
            Open a pool
          </a>
          <div className="filters" role="tablist" aria-label="Filter markets">
          {(["all", "live", "open", "legacy"] as const).map((id) => {
            return (
              <button
                key={id}
                type="button"
                role="tab"
                aria-selected={filter === id}
                className={filter === id ? "active" : ""}
                onClick={() => setFilter(id)}
              >
                {filterLabel(id)}
              </button>
            );
          })}
          </div>
        </div>
      </div>

      <label className="search-bar">
        <svg
          width="16"
          height="16"
          viewBox="0 0 24 24"
          fill="none"
          aria-hidden
        >
          <circle cx="11" cy="11" r="7" stroke="currentColor" strokeWidth="1.75" />
          <path
            d="M16.5 16.5 21 21"
            stroke="currentColor"
            strokeWidth="1.75"
            strokeLinecap="round"
          />
        </svg>
        <input
          ref={searchRef}
          type="search"
          placeholder="Search tokens"
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          aria-label="Search markets"
        />
        <kbd>⌘K</kbd>
      </label>

      <div className="pool-grid">
        {visible.map((pool) => {
          const i = pools.indexOf(pool);
          const result = data?.[i];
          const health =
            result?.status === "success" ? lensHealth(result.result) : undefined;
          return (
            <PoolCard
              key={pool.id}
              pool={pool}
              health={health}
              loading={isFetching}
            />
          );
        })}
      </div>
      {pools.length === 0 && (
        <p className="muted">No markets in the catalog yet.</p>
      )}
      {pools.length > 0 && visible.length === 0 && (
        <p className="muted">No markets match that search.</p>
      )}
    </section>
  );
}
