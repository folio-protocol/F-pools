/** [price, leverage, lpEquity, traderClaim, capacity, paused], all WAD except `paused`. */
export type Health = readonly [bigint, bigint, bigint, bigint, bigint, boolean];
