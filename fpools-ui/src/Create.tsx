import { useQueryClient } from "@tanstack/react-query";
import { useEffect, useMemo, useState, type FormEvent } from "react";
import {
  useAccount,
  usePublicClient,
  useWaitForTransactionReceipt,
  useWriteContract,
} from "wagmi";
import {
  isAddress,
  parseUnits,
  toHex,
  zeroAddress,
  type Address,
  type Hex,
} from "viem";
import { fPoolsFactoryAbi } from "./abis";
import { addresses, robinhoodChain } from "./config";
import { factoryConfigured } from "./factoryPools";
import type { OracleKind } from "./pools";

function randomSalt(): Hex {
  const bytes = new Uint8Array(32);
  crypto.getRandomValues(bytes);
  return toHex(bytes);
}

function optionalAddr(raw: string): Address {
  const v = raw.trim();
  if (!v) return zeroAddress;
  return v as Address;
}

export function CreatePage({
  disabled,
  onCreated,
}: {
  disabled: boolean;
  onCreated: () => void;
}) {
  const { address, isConnected } = useAccount();
  const client = usePublicClient();
  const queryClient = useQueryClient();
  const ready = factoryConfigured();

  const [kind, setKind] = useState<OracleKind>("stock");
  const [name, setName] = useState("");
  const [symbol, setSymbol] = useState("");
  const [underlying, setUnderlying] = useState("");
  const [feed, setFeed] = useState("");
  const [pauseToken, setPauseToken] = useState("");
  const [maxStaleness, setMaxStaleness] = useState("259200");
  const [twapPool, setTwapPool] = useState("");
  const [baseToken, setBaseToken] = useState("");
  const [twapWindow, setTwapWindow] = useState("3600");
  const [minLiq, setMinLiq] = useState("0.1");
  const [leverage, setLeverage] = useState("5");
  const [pendingHook, setPendingHook] = useState<Address | null>(null);
  const [status, setStatus] = useState("");
  const [working, setWorking] = useState(false);

  const { writeContractAsync, data: hash, reset } = useWriteContract();
  const { isLoading: confirming, isSuccess } = useWaitForTransactionReceipt({
    hash,
  });

  const parsed = useMemo(() => {
    const nm = name.trim();
    const sy = symbol.trim();
    const un = underlying.trim();
    if (!nm || !sy || !un) return { ok: false as const, reason: "Name, symbol, and ticker are required." };
    if (nm.length > 32) return { ok: false as const, reason: "Name is too long (32 chars)." };
    if (sy.length > 32) return { ok: false as const, reason: "Symbol is too long (32 chars)." };
    if (un.length > 12) return { ok: false as const, reason: "Ticker is too long (12 chars)." };
    if (!address) return { ok: false as const, reason: "Connect wallet." };
    let maxLeverage: bigint;
    try {
      maxLeverage = parseUnits(leverage.trim(), 18);
    } catch {
      return { ok: false as const, reason: "Leverage must be a positive number." };
    }
    if (maxLeverage == 0n) {
      return { ok: false as const, reason: "Leverage must be greater than 0." };
    }

    switch (kind) {
      case "stock": {
        if (!isAddress(feed.trim())) {
          return { ok: false as const, reason: "Chainlink feed must be a valid address." };
        }
        const pause = optionalAddr(pauseToken);
        if (pauseToken.trim() && !isAddress(pauseToken.trim())) {
          return { ok: false as const, reason: "Pause-check token must be a valid address." };
        }
        const stale = Number(maxStaleness);
        if (!Number.isFinite(stale) || stale <= 0) {
          return { ok: false as const, reason: "Staleness must be a positive number of seconds." };
        }
        return {
          ok: true as const,
          kind,
          stock: {
            name: nm,
            symbol: sy,
            underlying: un,
            chainlinkFeed: feed.trim() as Address,
            tokenForPauseCheck: pause,
            sequencerFeed: zeroAddress,
            maxStaleness: BigInt(Math.floor(stale)),
            hookOwner: address,
            maxLeverage,
          },
        };
      }
      case "crypto": {
        if (!isAddress(twapPool.trim()) || !isAddress(baseToken.trim())) {
          return {
            ok: false as const,
            reason: "TWAP pool and underlying token must be valid addresses.",
          };
        }
        const window = Number(twapWindow);
        if (!Number.isFinite(window) || window <= 0) {
          return { ok: false as const, reason: "TWAP window must be a positive number of seconds." };
        }
        let liq: bigint;
        try {
          liq = parseUnits(minLiq.trim() || "0", 18);
        } catch {
          return { ok: false as const, reason: "Min liquidity is not a valid amount." };
        }
        return {
          ok: true as const,
          kind,
          crypto: {
            name: nm,
            symbol: sy,
            underlying: un,
            twapPool: twapPool.trim() as Address,
            underlyingToken: baseToken.trim() as Address,
            twapWindow: window,
            minLiquidity: liq,
            hookOwner: address,
            maxLeverage,
          },
        };
      }
      default: {
        const _never: never = kind;
        return _never;
      }
    }
  }, [
    address,
    baseToken,
    feed,
    kind,
    leverage,
    maxStaleness,
    minLiq,
    name,
    pauseToken,
    symbol,
    twapPool,
    twapWindow,
    underlying,
  ]);

  async function onSubmit(e: FormEvent) {
    e.preventDefault();
    if (!parsed.ok || !client || !ready) return;
    setStatus("Mining a hook address…");
    setWorking(true);
    reset();
    const synth = randomSalt();
    const oracle = randomSalt();
    const risk = randomSalt();
    try {
      if (parsed.kind === "stock") {
        const mined = await client.readContract({
          address: addresses.factory,
          abi: fPoolsFactoryAbi,
          functionName: "mineStock",
          args: [parsed.stock, synth, oracle, risk],
        });
        setStatus("Waiting for confirmation…");
        setPendingHook(mined[1]);
        await writeContractAsync({
          address: addresses.factory,
          abi: fPoolsFactoryAbi,
          functionName: "createStock",
          args: [
            parsed.stock,
            { synth, oracle, risk, hook: mined[0] },
          ],
        });
      } else {
        const mined = await client.readContract({
          address: addresses.factory,
          abi: fPoolsFactoryAbi,
          functionName: "mineCrypto",
          args: [parsed.crypto, synth, oracle, risk],
        });
        setStatus("Waiting for confirmation…");
        setPendingHook(mined[1]);
        await writeContractAsync({
          address: addresses.factory,
          abi: fPoolsFactoryAbi,
          functionName: "createCrypto",
          args: [
            parsed.crypto,
            { synth, oracle, risk, hook: mined[0] },
          ],
        });
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message.split("\n")[0] : "Create failed.";
      setStatus(msg ?? "Create failed.");
      setPendingHook(null);
    } finally {
      setWorking(false);
    }
  }

  useEffect(() => {
    if (!isSuccess || !pendingHook) return;
    void queryClient.invalidateQueries();
    onCreated();
    window.location.hash = `#/pool/${pendingHook.toLowerCase()}`;
  }, [isSuccess, onCreated, pendingHook, queryClient]);

  const busy = confirming || working;
  const cta = !isConnected
    ? "Connect wallet"
    : disabled
      ? "Switch to Robinhood Chain"
      : !ready
        ? "Factory not deployed"
        : busy
          ? "Opening pool…"
          : "Open pool";

  const canSubmit = isConnected && !disabled && ready && parsed.ok && !busy;

  return (
    <section className="create-page">
      <a className="back" href="#/">
        ← Explore
      </a>
      <p className="eyebrow">Permissionless</p>
      <h1>Open a pool</h1>
      <p className="explore-copy">
        Anyone can deploy a USDG perp. Folio mines a Uniswap v4 hook
        address, wires the oracle, and lists the book. You (or anyone) add
        backing after.
      </p>

      {!ready && (
        <p className="banner warn-banner">
          The factory isn’t configured on this build. Set{" "}
          <code>VITE_FACTORY</code> after{" "}
          <code>DeployFPoolsFactory.s.sol</code> broadcasts.
        </p>
      )}

      <form className="card create-card" onSubmit={onSubmit}>
        <div className="filters create-kinds" role="tablist" aria-label="Oracle kind">
          {(["stock", "crypto"] as const).map((id) => {
            const label = id === "stock" ? "Stock · Chainlink" : "Crypto · v3 TWAP";
            return (
              <button
                key={id}
                type="button"
                role="tab"
                aria-selected={kind === id}
                className={kind === id ? "active" : ""}
                onClick={() => setKind(id)}
              >
                {label}
              </button>
            );
          })}
        </div>

        <label>
          Name
          <input
            value={name}
            onChange={(e) => setName(e.target.value)}
            placeholder="HOODx5"
            maxLength={32}
          />
        </label>
        <label>
          Symbol
          <input
            value={symbol}
            onChange={(e) => setSymbol(e.target.value)}
            placeholder="HOODx5"
            maxLength={32}
          />
        </label>
        <label>
          Underlying ticker
          <input
            value={underlying}
            onChange={(e) => setUnderlying(e.target.value)}
            placeholder="HOOD"
            maxLength={12}
          />
        </label>
        <label>
          Max leverage
          <input
            value={leverage}
            onChange={(e) => setLeverage(e.target.value)}
            placeholder="5"
            inputMode="decimal"
          />
        </label>

        {kind === "stock" ? (
          <>
            <label>
              Chainlink USD feed
              <input
                value={feed}
                onChange={(e) => setFeed(e.target.value)}
                placeholder="0x…"
              />
            </label>
            <label>
              Pause-check token (optional)
              <input
                value={pauseToken}
                onChange={(e) => setPauseToken(e.target.value)}
                placeholder="Robinhood token with oraclePaused()"
              />
            </label>
            <label>
              Max staleness (seconds)
              <input
                value={maxStaleness}
                onChange={(e) => setMaxStaleness(e.target.value)}
                inputMode="numeric"
              />
            </label>
          </>
        ) : (
          <>
            <label>
              Uniswap v3 pool
              <input
                value={twapPool}
                onChange={(e) => setTwapPool(e.target.value)}
                placeholder="Underlying / USDG pool"
              />
            </label>
            <label>
              Underlying token
              <input
                value={baseToken}
                onChange={(e) => setBaseToken(e.target.value)}
                placeholder="0x…"
              />
            </label>
            <label>
              TWAP window (seconds)
              <input
                value={twapWindow}
                onChange={(e) => setTwapWindow(e.target.value)}
                inputMode="numeric"
              />
            </label>
            <label>
              Min v3 liquidity
              <input
                value={minLiq}
                onChange={(e) => setMinLiq(e.target.value)}
              />
            </label>
          </>
        )}

        <p className="muted create-note">
          Quote is USDG on Robinhood Chain ({robinhoodChain.id}). L_max is
          set at create; live leverage follows LP vs trader equity. Empty
          books need LP backing before anyone can buy.
        </p>

        <button type="submit" className="primary" disabled={!canSubmit}>
          {cta}
        </button>
        {status && <p className="muted create-status">{status}</p>}
      </form>
    </section>
  );
}
