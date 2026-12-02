import type { Health } from "./lensTypes";

const WAD = 10n ** 18n;
const INF = 10n ** 31n;

/**
 * FPoolsLens.poolHealth -> the UI's health tuple.
 * capacity = max underlying up-move before trader claim exceeds backing:
 *   T(1 + L r) = Y  =>  r = LPE / (T * L)   (WAD fraction; "∞" when T or L is 0)
 */
export function lensHealth(
  r: readonly [bigint, bigint, bigint, bigint, boolean],
): Health {
  const [price, lev, lpEq, claim, dormant] = r;
  const exposure = (claim * lev) / WAD;
  const capacity = exposure === 0n ? INF : (lpEq * WAD) / exposure;
  return [price, lev, lpEq, claim, capacity, dormant];
}
