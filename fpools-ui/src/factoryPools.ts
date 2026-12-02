import { useMemo } from "react";
import { useReadContract, useReadContracts } from "wagmi";
import { zeroAddress } from "viem";
import { fPoolsFactoryAbi } from "./abis";
import { addresses } from "./config";
import type { OracleKind, PoolConfig } from "./pools";

function asOracleKind(kind: number): OracleKind {
  switch (kind) {
    case 0:
      return "stock";
    case 1:
      return "crypto";
    default:
      return "stock";
  }
}

export function useFactoryPools(): PoolConfig[] {
  const factory = addresses.factory;
  const enabled = factory !== zeroAddress;

  const { data: count } = useReadContract({
    address: factory,
    abi: fPoolsFactoryAbi,
    functionName: "poolCount",
    query: { enabled },
  });

  const n = count === undefined ? 0 : Number(count);
  const { data } = useReadContracts({
    contracts: Array.from({ length: n }, (_, i) => ({
      address: factory,
      abi: fPoolsFactoryAbi,
      functionName: "pools" as const,
      args: [BigInt(i)] as const,
    })),
    query: { enabled: enabled && n > 0 },
  });

  return useMemo(() => {
    if (!data) return [];
    const out: PoolConfig[] = [];
    for (const row of data) {
      if (row.status !== "success") continue;
      const [
        hook,
        synth,
        ,
        ,
        ,
        oracleKind,
        chainlinkFeed,
        twapPool,
        name,
        symbol,
        underlying,
      ] = row.result;
      if (!hook || hook === zeroAddress) continue;
      const kind = asOracleKind(Number(oracleKind));
      out.push({
        id: hook.toLowerCase(),
        name,
        symbol,
        underlying,
        hook,
        synth,
        fee: 3000,
        tickSpacing: 60,
        status: "active",
        oracleKind: kind,
        chainlinkFeed:
          kind === "stock" && chainlinkFeed !== zeroAddress
            ? chainlinkFeed
            : undefined,
        twapPool:
          kind === "crypto" && twapPool !== zeroAddress ? twapPool : undefined,
        origin: "open",
        note: "Opened on Folio",
      });
    }
    return out;
  }, [data]);
}

export function factoryConfigured(): boolean {
  return addresses.factory !== zeroAddress;
}
