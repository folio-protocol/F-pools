# FPools — System Reference (HEAD, anchored-mark design)

Status: describes the code on HEAD (next deploy). Live V1 (TSLAx5) and PONSx5 are older, immutable, and use the stored compounding mark. Sections 4, 8 and 10 include the volatility-decay term, dynamic band fees and stale-oracle LP exit, all implemented and tested on HEAD. Section 11 records the design reasoning and what is still open.

Related: `NVDAx5_DEVELOPMENT.md` §17 (design detail), `MATH_AUDIT.md` M7 (equations, closures). **Resume / pause:** [PAUSE_STATE.md](./PAUSE_STATE.md).

---

## 1. What it is

A fungible, USDG-settled synthetic leveraged long on a tokenized stock or crypto asset, traded on a Uniswap v4 pool. Contracts are generic; the asset name and symbol are constructor arguments (`NVDAx5`, `TSLAx5`, ...).

- **Traders** buy the synth token with USDG. The token is a claim on pool backing.
- **LPs** deposit USDG as backing (`addBacking`). They are the counterparty: they are short the asset.
- There is no per-trader position ledger and no separate vault. The hook holds backing and mints/burns synth inventory.

Production execution is Uniswap Universal Router V2.1.1 with SETTLE → SWAP → TAKE.

## 2. Contracts

| Contract | Role |
|---|---|
| `FPoolsToken` | ERC-20 synth. Hook mints/burns. |
| `FPoolsHook` | v4 hook. Executes buys/sells at the mark, holds backing, LP shares, fees. Reads moved to `FPoolsLens` (§13, §14). |
| `RiskManager` | Stores the anchor, computes the mark and leverage. Owned by the hook. |
| `OracleAdapter` / `TwapOracleAdapter` | `IOracle.price()` in WAD. Reverts when stale or paused. Stock (Chainlink) or crypto (v4 TWAP). |
| `WadMath` | `lnWad`, `expWad` (Solady, MIT, credit Remco Bloemen) and `lnAddExp`. |
| `FPoolsFactory` + deployers | CREATE2 deploy of token, oracle, risk manager, hook (mined hook address flags). |

`RiskManager(maxLeverage, oracle)`: both immutable. `FPoolsHook` checks `risk.oracle() == oracle` at construction (`OracleMismatch`).

## 3. Core quantities

```text
X   traders' tokens (tracked in the anchor, not read from live balances)
Y   total backing in USDG, WAD-scaled (hook.backing × quoteScale)
P   the mark: the price at which the hook fills every buy and sell
T   trader claim      = X × P
LPE LP equity         = Y − T      (floored at 0)
s   T / Y             share of the pool owned by longs
```

Identity: `T + LPE = Y`. Trader gains are LP losses, dollar for dollar.

## 4. The mark

The mark is a pure function of the **live oracle price** and an **anchor**. No oracle sync is needed for it to be correct.

```text
Anchor { S0 (oracle), ln S0 (int96), t0 (uint32), ln P0, P0 (mark), X0, Y0 }   3 storage slots
e    = Lmax · ln(S / S0)  −  κ · (t − t0)           κ = volatility decay (below), 0 when sigmaRef = 0
R    = exp(e)
P(S) = P0 · Y · R / (LPE0 + T0 · R)        with T0 = X0·P0, LPE0 = Y0 − T0
no longs:  P = P0 · R
```

**Volatility decay.** A mark that depends only on the oracle is a derivative, so it needs a time term to be fair. `κ` is per year, evaluated at the anchor's long share `s0 = T0/Y0`:

```text
κ = ½ · σ_ref² · Lmax · ( Lmax · (1 − 2·s0) − 1 )
```

- Positive when `s0` is small (longs pay LPs). Zero at `s0 = 0.4` for 5×. Negative above (longs earn carry).
- `σ_ref` is `RiskManager.sigmaRef`: one immutable annual volatility per market (WAD, calendar time, capped at 500%). `0` turns decay off.
- Time is calendar time since the anchor, so the mark keeps decaying on weekends and while the oracle is stale. The first fresh print then applies the whole gap. `σ_ref` should be calibrated to calendar-year variance.
- The mark is capped at `Y0 / X0`, so `X · P ≤ Y` holds exactly (no rounding dust above backing).

- Evaluated in log space: `lnP = lnP0 + lnY + e − lnAddExp(lnLPE0, lnT0 + e)`, `e = Lmax·(lnS − lnS0)` clamped to ±40e18, `lnP` clamped to [−100e18, 45e18].
- `T < Y` for every finite oracle price. The pool cannot be drained by a rally.
- Path independent in the oracle: down then up returns to the same mark while the book is unchanged. An unsynced gap equals the path of small steps.
- `Y = 0` freezes the mark. `X = 0, Y > 0` gives leverage `Lmax`.

**Re-anchor.** `reanchor(pOracle, Y, X)` (hook-only) rewrites the anchor on every fill, `addBacking`, `removeBacking`, and optional `sync()`. Every change to `backing` or `X` is followed by `_reanchor` in the same transaction. The oracle is read once per entry point (`_markCtx()`).

**Lenses.** `markPrice()` falls back to the mark at the last anchored oracle price (decayed to now) if the oracle reverts (stale or paused).

## 5. Leverage (budget model)

```text
L_long  = Lmax · (1 − s)       trader leverage
L_short = Lmax · s             LP leverage
L_long + L_short = Lmax
```

Whichever side holds more of the pool has less leverage. Balanced book (`s = 0.5`) gives each side `Lmax/2` (2.5× at 5×). Examples at 5×:

| s | Longs | LPs | Reading |
|---|---|---|---|
| 5% | 4.75× | 0.25× | mostly LP money |
| 50% | 2.5× | 2.5× | balanced |
| 95% | 0.25× | 4.75× | mostly long money |

Large buys lower everyone's leverage and large LP deposits raise it. There is **no whale cap** (decision: let them push leverage down if that is their aim).

## 6. Behavior in the main scenarios

Y = $100k, start mark $100, 5× max.

| Book | Oracle | Mark | Longs PnL |
|---|---|---|---|
| 5% longs | −10% | 60.3 | −$2.0k |
| 5% longs | +10% | 156 | +$2.8k |
| 5% longs | −50% | 3.3 | −$4.8k |
| 50% longs | −10% | 74.3 | −$12.9k |
| 50% longs | +10% | 123.4 | +$11.7k |
| 50% longs | +100% | 193.9 | +$47.0k (LP equity $3k) |
| 95% longs | +10% | 101.9 | +$1.8k |

- Longs can never be paid more than the pool. +300% on a 50% book leaves LP equity at $98, not zero.
- The mark is **convex on the way up** for thin books: +10% at 5× on a book with no longs is 1.61×, not 1.5×.
- The book changes the path: from 25% longs, rally +50% (mark 287). Oracle back to 100 with no trades gives exactly 100. A $20k buy at the top first gives 112. An LP exit of half the equity at the top gives 137.

PONSx5 replay: oracle −36% unsynced on a ~4.23× book gives about 0.0615 of the start mark. A $2 buy mints about 32 tokens (the old contract minted 1.994e18 at 1 wei).

## 7. Trading

- **Buy:** `backing += amountIn − protocolFee`, `X += amountOut`, re-anchor. Reverts `BelowMinPrice` when dormant.
- **Sell:** `backing −= amountOut + protocolFee`, `X −= amountIn`, re-anchor. Never gated.
- Fills are at the mark. `FPoolsLens.previewBuy`, `previewSell`, `previewBuyImpact` give frontend quotes (see §13).
- `hookData` carries a minimum-out for slippage (`Slippage`).
- Sandwiched flows use the v4 pool's PoolManager balances; `xTrader()` reads the anchor so in-flight balances do not distort X.

## 8. LPs

- `addBacking(quoteIn)`: mints shares against **post-mark** equity. First LP (or zero equity) is 1:1 in WAD. Mint fee goes to the protocol treasury.
- `removeBacking(shares)`: pays `shares / totalShares × LPE` at the live mark, minus the redeem fee. The fee stays in Y for remaining LPs; the last LP's fee goes to the protocol. Never gated by dormancy.
- **Stale oracle:** if the oracle reverts (stale feed, paused token), `removeBacking` prices at the last fresh oracle price with decay accrued to now. Swaps and `addBacking` still revert. Trade-off: an informed LP can exit at a stale price just before a gap, and the cost lands on the remaining LPs and longs. Accepted for stock pools.
- Share epoch: if equity is exactly zero when someone adds backing, `shareEpoch` advances and old balances read as zero (`sharesOf`), so wiped LPs cannot claim new capital. A safety net; not reachable from a rally.

## 9. Dormancy

`initialize` stores `minPrice = max(1, startMark / 1e6)`. Buys revert below it; sells and LP exits stay open. Recovery is automatic when the oracle returns. If LPs withdrew while longs stayed, the thinner pool wakes at a lower mark than the start (tested). `FPoolsLens.poolHealth(hook)` returns `dormant`, which is `price < minPrice`.

Dormancy for a thin book needs roughly a −93% oracle move; a 1 wei mark needs about −99.975% at 5×.

### 9.1 Re-strikes (splits) and the empty-book re-peg

`initialize` also records `strikeMark` (the starting mark) and `strikeRatio = startMark / oracle`. On every `sync()`, `addBacking` and `removeBacking` (never inside a swap: the hook checks `poolManager.isUnlocked()` so synth in flight cannot cross a split), the hook checks two things:

- **Re-strike** (`RiskManager.restrikeDue`): longs are outstanding and the mark has left `[strikeMark / 100, strikeMark × 100]`. The mark moves from `P` to `P' = oracle × strikeRatio`, and `X_trader` and every token balance are multiplied by `k = P / P'`: a reverse split after a wipeout (`k < 1`), a forward split after a run-up (`k > 1`). The claim `X·P`, LP equity, both leverages and each holder's value are unchanged, and the mark's future path is the old path divided by `k`. `strikeMark` and `minPrice` move to the new mark. At 500× a ~1% oracle move trips it; at 5× a crash of roughly −60% or more does.
- **Re-peg** (`RiskManager.repegDue`): the book has no longs (`X_trader == 0`) and the mark is off `oracle × strikeRatio`. The mark is set there; nothing is scaled and the split count does not move. The first buyer enters at the underlying's price.

`FPoolsToken` stores each balance with the split count (`epoch`) it was last written in and converts it lazily, in one step, from the running sum `cumLnScale` of `ln k`: `balance = exp(ln raw + cumLnScale[now] − cumLnScale[then])`. Products are taken in log space so they keep full relative precision however deep the split (`expWad(ln k)` as a WAD integer would keep only the digits of `k` above 1e-18). `totalSupply` converts the same way plus 1 wei; burns saturate at 0. Splits emit `Restrike(epoch, lnScale)`, not `Transfer`. Integrations that cache balances (other AMMs, vaults, ERC-6909 balances in the PoolManager) are not notified.

`X_trader` is rescaled once per split (rounded up) while balances convert in one step, so they agree to ~1e-18 relative plus a few wei per split. Sells floor `X_trader` at 0 and, after a split, clear a remainder of at most `X_DUST = 1e9` wei (1e-9 tokens), so the last seller always exits and the empty book re-pegs. LP wipeouts are out of scope: a re-strike does not restore LP equity.

## 10. Backing integrity and fees

- `Y` is **tracked** (`backing`), not read from the balance. A plain ERC-20 transfer cannot be reverted, so a donation is excess. It cannot move the mark or leverage. Owner calls `sweepExcess(to)` for `balance − (backing + accruedProtocolFees)`.
- Fees (constructor config, immutable): `swapFeeBps`, `protocolFeeBps` (share of swap fee), `mintFeeBps`, `redeemFeeBps`. Each base fee plus `maxSurchargeBps` must stay within `MAX_FEE_BPS = 1000`.
- **Dynamic band fees.** Config `bandLowBps`, `bandHighBps`, `maxSurchargeBps` (all 0 = off; need `low < high ≤ 10000`, else `InvalidBand`). The fee of an action depends on the long share `s = T/Y` it leaves behind:

  | Action | Pushes `s` | Surcharge when it lands |
  |---|---|---|
  | Buy | up | above `bandHighBps` |
  | LP exit | up | above `bandHighBps` |
  | Sell | down | below `bandLowBps` |
  | LP add | down | below `bandLowBps` |

  The surcharge ramps linearly from 0 at the band edge to `maxSurchargeBps` at `s = 100%` (above) or `s = 0` (below). Landing inside the band, or moving toward it, pays only the base fee. There is no cap on trade size: a whale can push `s` out, and pays more the further it goes. Swap surcharges split with the protocol like the base fee. The LP-add surcharge stays in Y for existing LPs (the payer gets no shares for it). The LP-exit surcharge stays in Y for remaining LPs. Last-LP exits are exempt. Lenses (on `FPoolsLens`): `previewBuy`, `previewSell`, `previewAddBacking`, `previewRemoveBacking`, `feeBps(hook, kind, quoteNative)`. Surcharge for exact-out sells is read at the net amount (approximation). Protocol fees accrue and are pulled with `collectProtocolFees()` to the protocol treasury (§13).
- Quote decimals: 6 (USDG). `quoteScale` converts to WAD.
- `sync()` is permissionless and optional (re-anchor).

**Removed from earlier versions:** `setLeverage`, `applyOracle`, `previewMark`, `maybeClearPause`, `newLongsPaused`, `inventoryTarget`, the bank-run clamp, `LpWithdrawBlocked`.

**Verified:** 180 non-fork tests pass, including a closed-form fuzz, the PONSx5 replay, band-fee tests, decay formula and fairness tests, and invariants (claim ≤ Y, `Y = T + LPE`, leverage budget, tracked backing ≤ balance, anchor = book) run with decay off and on (512 runs, depth 60, with time passing). Sizes: `FPoolsHook` 19,454 B; `FPoolsHookDeployer` 24,007 B and `FPoolsHookMiner` 24,326 B (they embed the hook creation code) against the 24,576 B limit, so the hook has about 250 B of headroom before the miner breaks.

---

## 11. Design decisions and status

### 11.1 Dynamic fees (implemented)

Goal: keep `s = T/Y` inside a target band and charge for pushing the extremes.

- Band: proposed `s ∈ [0.20, 0.60]` (to be tuned).
- Inside the band: base fee. Outside: the fee on the action that pushes `s` further out rises with distance from the band (linear ramp, capped at `MAX_FEE_BPS`). Actions that move `s` back inside stay at base fee.
  - `s` too high: buys and LP exits cost more; sells and LP adds stay at base.
  - `s` too low: LP adds and sells cost more; buys stay at base.
- Fees stay in Y for LPs (the protocol share is unchanged).
- Fees compensate LPs on flow only. They do not charge holders for holding.

### 11.2 LP exit on a stale oracle (implemented)

`removeBacking` should use the last fresh (anchored) mark when the oracle reverts. Stock pools only (weekend staleness). Swaps still revert while stale. Needs a re-anchor path that keeps the anchored oracle price.

### 11.3 Whale cap (decision: none)

No cap on `T/Y`. Leverage collapse is the intended price signal.

### 11.4 Volatility decay (implemented; σ_ref values still to choose)

**The finding.** The mark depends only on the oracle price, so it carries no volatility decay. A rebalanced 5× product normally decays in chop, and that decay is what pays the counterparty. Without it, the closed form is not a martingale. Monte Carlo (driftless oracle, 60% vol, 30 days, daily steps, no fees): mean longs PnL as a share of notional is **+26% on a 5% book**, +6% at 25%, −3% at 50%, −6% at 80%. The earlier per-print model was roughly fair (mean about 0). LP losses are capped by Y, so the bleed is bounded but real, and biggest on thin books.

**The fair fix.** A mark that is a function of oracle and time must satisfy `θ = −½σ²S²·f''`. For this book:

```text
κ = ½ · σ² · Lmax · ( Lmax·(1 − 2s) − 1 )
exponent: e = Lmax · ln(S/S0) − κ · (t − t0)
```

- Positive on thin-long books (longs pay LPs). Zero at `s = 0.4` for 5×. Negative above (longs earn carry).
- With the right σ, mean longs PnL is within about ±1.6% over 30 days at every book size.
- With σ off by 30%, the error is ±12–16% per month on a 5% book and about ±2% on balanced or heavy-long books.

**Happy medium (implemented).**

1. **σ_ref:** one fixed, immutable value per market, set at deploy from recent realized volatility and rounded down slightly (an under-estimate favors holders; an over-estimate favors LPs; thin books are most sensitive).
2. **Which s:** use the anchor's `s0` in `κ`. It is cheap and exact for short windows. Every trade and sync re-anchors, which bounds the error. Midpoint `s` is a later upgrade for long unanchored windows.
3. **Time:** calendar time, with σ_ref calibrated to the calendar-year variance (it already averages in weekend gaps). Trading-time decay is a later upgrade.
4. **Safety clamps:** cap `κ·Δt` per read so a long idle gap cannot move the mark by more than the exponent clamp already allows.
5. **Until it ships:** thin-book LPs carry the expected bleed. Dynamic fees (11.1) and a bias toward a higher `s` partly offset it.

**Not recommended:** measuring realized variance from oracle prints. It needs stored state and syncs and cannot see the path inside a gap, the same weakness as the incident.

### 11.5 What shipped

- Dynamic band fees and stale-oracle LP exit (11.1, 11.2): `FPoolsHook`, `FPoolsBandFees.t.sol`.
- Decay term (11.4): `t0` in the anchor, immutable `sigmaRef` in `RiskManager`, `κ` evaluated at the anchor's `s0`, mark capped at `Y0/X0`. Tests: `RiskDecay.t.sol` (formula vs reference, sign change at `s0 = 0.4`, linear in time, stale lens, a binomial-lattice fairness check that the expected claim stays within 3% over 30 days at 5/25/50/80% books, and the same check showing the undecayed mark overpays longs), `FPoolsDecayLab.t.sol` (router path), and the invariant suite with decay on.
- Plumbing: `RiskManager(maxLeverage, oracle, sigmaRef)`; factory `StockParams` / `CryptoParams` carry `sigmaWad`; `DeployFPools.s.sol` reads optional `sigmaWad` from the config JSON (default 0 = off). Factory `HookFees` carries the three band fields (uniform across markets).

**Still to do before a deploy:** choose `sigmaWad` per market (none of the `script/config/*.json` files set it yet, so they deploy with decay off) and the band and surcharge values (the deploy script and factory scripts currently pass 0, which turns band fees off).

---

## 12. Known open items

- Gas of ln/exp per swap is not measured.
- Hook size: 14.6 KB after the lens move; the hook deployer is 18.8 KB against the 24,576 B limit, so there is about 5.7 KB of headroom.
- `σ_ref` mismatch is the remaining economic risk: a 30% error costs about ±12–16% a month on a 5% long book and about ±2% on balanced or heavy-long books.
- The anchor-`s0` approximation of `κ` drifts over long unanchored windows; every trade, backing change or `sync()` re-anchors. A midpoint `s` is a later upgrade.
- Protocol-fee dust between `backing` and the balance.
- Capacity enforcement and the capacity lenses are removed (§13). There is no bank-run state.
- Crypto TWAP window (60s) remains an accepted open issue (`SECURITY_AUDIT.md`).
- Live-chain state in earlier incident analysis was inferred from code, not read on-chain.

---

## 13. Protocol, ownership, lens and hardening (audit pass)

**Ownership and treasury**
- The hook is owned by the wallet named at deploy (`FeeConfig.owner` / `hookOwner`). The owner can only `sweepExcess(to)` (tokens sent to the hook outside `addBacking`; never backing or fees). The owner cannot touch fees, treasury, pricing or backing, and there are no pauses.
- The treasury lives in one place: `FPoolsProtocol` (the factory inherits it; standalone deploys use their own instance). Every hook reads `protocol.treasury()` live in `collectProtocolFees()`. `setTreasury` (owner of the protocol, two-step ownership) moves every market at once. `collectAll(hooks[])` is permissionless and skips entries that revert or are not contracts. The hook's `setTreasury` and `TreasurySet` are gone.

**Factory**
- Permissionless: anyone can call `createStock` / `createCrypto`. One switch, `creationEnabled` (default `true`), set by the factory owner with `setCreationEnabled(bool)`: `false` makes both revert `CreationDisabled`; `true` resumes. It is reversible and does not touch existing markets. `mineStock` / `mineCrypto` stay callable. The oracle allowlist is unchanged.

**Lens**
- Previews, health and registry reads moved to the stateless `FPoolsLens`: `snapshot(hook)`, `snapshots(factory, offset, limit)`, `account(hook, user)`, `poolHealth(hook)` (returns `price, lev, lpEq, claim, dormant`), `previewBuy`, `previewSell`, `previewBuyImpact` (returns `synthOut, longShareAfterBps, feeBps`), `previewAddBacking`, `previewRemoveBacking`, `feeBps`, `protocolOverview(factory)`, `pendingProtocolFees`. The hook keeps `feeBps(kind, notionalWad)`, `yPool`, `xTrader`, `markPrice`, `sharesOf`, `protocolTreasury`. The frontend must point its preview and health calls at the lens.

**Removed**
- Capacity enforcement (`minCapacityWad`, `CapacityTooLow`, `maxBuyForCapacity`). Leverage decays as longs win, so claim never exceeds backing; the fee band is the incentive layer instead.

**Hardening**
- Permissions: `beforeInitialize`, `beforeAddLiquidity` (always reverts), `beforeSwap`, `beforeSwapReturnDelta`. The `beforeRemoveLiquidity` hook is dropped: no v4 position can exist, so there is nothing to remove.
- `_beforeSwap` and the LP entry points are guarded by a transient-storage reentrancy guard (`TransientReentrancyGuard`).
- Checks-effects-interactions: `backing`, shares and the anchor are written before any token moves, in `addBacking`, `removeBacking` and both fills.
- `addBacking` measures the balance change and reverts `UnexpectedTransferAmount` for fee-on-transfer quote tokens.
- The v4 `PoolManager` already enforces that the hook's currency delta is zero at the end of every `unlock`, so a swap that left the hook with a non-zero delta would revert (`CurrencyNotSettled`); every passing swap test is evidence of that.

---

## 14. What each contract does

### 14.1 In simple language

Think of one market (say "TSLAx5") as a small exchange with one rule: the price follows the real stock price, multiplied by 5, and nothing else sets it.

- **`FPoolsToken`** is the coin traders hold. It is a normal ERC-20 token. Only the hook can create or destroy it, and that right is fixed once and never moves.
- **`FPoolsHook`** is the exchange itself. When someone buys or sells, the hook prices the trade from the oracle (not from a normal Uniswap curve), takes or pays out the dollars, and creates or destroys tokens to match. It also keeps the pot of dollars that liquidity providers put in, tracks who owns what share of that pot, and collects fees. Each market has one hook, owned by the wallet that made it.
- **`RiskManager`** is the hook's calculator and notebook. It remembers the last price and the book at that moment, then works out the current token price, how much leverage buyers get right now, and whether buying is allowed. Only its hook can write to it.
- **`OracleAdapter`** reads the real stock price from Chainlink and refuses to answer if the price is stale, the token is paused, or the chain's sequencer is down.
- **`TwapOracleAdapter`** does the same job for crypto markets, using the average price from a Uniswap v3 pool over a time window.
- **`WadMath`** is a small maths helper (logarithm and exponential) that the RiskManager uses to compute the price accurately.
- **`FPoolsFactory`** is the market maker's assembly line. Anyone can call it to create a new market: it builds the token, oracle, risk manager and hook, wires them together, and records the market in a list. The owner has one on/off switch that stops new markets from being created.
- **`FPoolsProtocol`** is the shared back office. It stores the one treasury address that all markets pay protocol fees to, and can collect fees from many markets at once. The factory includes it.
- **`FPoolsLens`** is the read-only dashboard. It answers questions like "what is the price, the leverage and the health of this market?", "what would I get for buying $100?", and "list all markets". It cannot change anything, and trading does not need it.
- **Deployers and the miner** (`FPoolsTokenDeployer`, `FPoolsOracleDeployer`, `FPoolsRiskDeployer`, `FPoolsHookDeployer`, `FPoolsHookMiner`) are helper contracts the factory uses to build things. The miner finds a special address for the hook, which Uniswap v4 requires.
- **`FPoolsHookFlags`** is a one-line reference for which v4 hook features the hook uses.
- **`TransientReentrancyGuard`** is a lock that stops a contract from being called again while it is halfway through an action.
- **`IOracle`** is the one-function contract shape ("give me a price") that both oracles follow.

### 14.2 In technical language

| Contract | Responsibility and key interface |
|---|---|
| `FPoolsToken` | ERC-20 (18 dec) with a one-shot `setMinter(hook)` (`MinterAlreadySet`, `ZeroMinter`). `mint` / `burn` revert `NotMinter` for anyone else. Ownership is renounced by the factory after wiring. |
| `FPoolsHook` | `BaseHook` + `Ownable` + `TransientReentrancyGuard`. Permissions: `beforeInitialize` (pins the canonical key: synth/quote pair, `poolFee`, `tickSpacing`; one-shot), `beforeAddLiquidity` (always reverts `AddLiquidityDirectToHook`), `beforeSwap` + `beforeSwapReturnDelta` (custom curve). Fills at `risk.markAt(oracle.price())`: `take` the input, mint or burn the synth, `sync`/`transfer`/`settle` the output, return a `BeforeSwapDelta` that replaces the CLAMM. State: tracked `backing` (native quote units, never `balanceOf`), `accruedProtocolFees`, `lpShares` / `shareEpoch` (an epoch bump invalidates old shares after a zero-equity recap), and the immutable fee config (`swapFeeBps`, `protocolFeeBps`, `mintFeeBps`, `redeemFeeBps`, band and surcharge). Entry points: `addBacking`, `removeBacking` (stays open on a stale oracle via `_markCtxOrLastFresh`), `collectProtocolFees` (pays `protocol.treasury()`), `sweepExcess` (owner), `sync`, `feeBps(kind, notionalWad)`. Writes effects (`backing`, shares, anchor) before any token transfer. |
| `RiskManager` | Owned by the hook. Holds the `Anchor` (oracle price and log, timestamp, log mark, mark, `x`, `y`). `markAt(pOracle)` evaluates the closed-form mark `P = P0·Y·R/(LPE0+T0·R)`, `R = exp(Lmax·ln(S/S0) − κ·Δt)`, capped at `Y0/X0`. `reanchor(pOracle, y, x)` re-bases the anchor after every change to the book. Also leverage math (`leverageAt`, `shortLeverageAt`, `leverageFromEquities`), claim and equity helpers, `assertBuyAllowed` (dormancy floor `minPrice`), and `sigmaRef` / `maxLeverage` immutables. |
| `OracleAdapter` | `IOracle.price()` (WAD) over a Chainlink feed. Reverts on stale rounds (weekday and weekend staleness limits), on `oraclePaused()` of the underlying token, and on a down or recovering L2 sequencer feed. |
| `TwapOracleAdapter` | `IOracle.price()` from a Uniswap v3 pool's `observe` TWAP over `twapWindow`, with a `minLiquidity` check and decimal normalisation against the quote token. |
| `IOracle` | `price() returns (uint256 wad)`. Must revert when it cannot give a trustworthy price. |
| `WadMath` | `lnWad`, `expWad` (Solady) and `lnAddExp` for log-space evaluation of the mark. |
| `FPoolsFactory` | `FPoolsProtocol` + registry. `createStock` / `createCrypto` validate params and the oracle allowlist, then CREATE2 the token, oracle, risk manager and hook with the satellite deployers. It also wires minter and risk ownership, initialises the anchor, initialises the v4 pool, and records a `PoolRecord`. Gated only by `creationEnabled`. Views: `poolCount`, `hookAt`, `getPool`, `mineStock`, `mineCrypto`. Owner: `setCreationEnabled`, oracle allowlist add/remove, `setTreasury` (via the protocol base). |
| `FPoolsProtocol` | `Ownable2Step`. Stores `treasury` (read by every hook as `IFPoolsProtocolConfig`). `setTreasury` is owner-only. `collectAll(hooks[])` low-level calls `collectProtocolFees()` on each and skips failures. No power over any market's backing or pricing. |
| `FPoolsLens` | Stateless. `snapshot`, `snapshots(factory, offset, limit)`, `account`, `poolHealth`, `previewBuy` / `previewSell` / `previewBuyImpact` / `previewAddBacking` / `previewRemoveBacking` (mirror the hook's fill maths and fee kinds), `feeBps`, `protocolOverview`, `pendingProtocolFees`. |
| `FPoolsTokenDeployer`, `FPoolsOracleDeployer`, `FPoolsRiskDeployer`, `FPoolsHookDeployer` | CREATE2 deployers with `predict` / `deploy`. Split out so the factory stays under EIP-170. The hook deployer embeds the hook creation code. |
| `FPoolsHookMiner` | View-only salt search so the CREATE2 hook address carries the permission bits. `FeeConfig` is part of the init-code hash, so a different fee schedule or owner changes the address. |
| `FPoolsHookFlags` | `permissionFlags()`: `BEFORE_INITIALIZE | BEFORE_ADD_LIQUIDITY | BEFORE_SWAP | BEFORE_SWAP_RETURNS_DELTA`. Must match `getHookPermissions()`. |
| `TransientReentrancyGuard` | `nonReentrant` on an EIP-1153 transient slot; cleared by the EVM at transaction end, so it cannot stay locked. |

**Who can change what**

| Actor | Can | Cannot |
|---|---|---|
| Factory owner | Toggle `creationEnabled`, edit the oracle allowlist, set the treasury, collect fees | Touch any market's backing, price, fees or hook |
| Hook owner (deployer wallet) | `sweepExcess` (stray transfers only) | Change fees, treasury, price or backing; pause |
| Anyone | Create markets (while enabled), trade, `addBacking` / `removeBacking`, `sync`, `collectProtocolFees` / `collectAll` | Redirect fees (they only go to the treasury) |
