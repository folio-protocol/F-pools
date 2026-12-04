// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {IOracle} from "./IOracle.sol";
import {WadMath} from "./WadMath.sol";

/// @notice Book-level mark, leverage, and solvency. One protocol book. No per-wallet positions.
///
/// The mark is a function of the live oracle, not a stored running product.
///
/// Leverage budget: with `s = T / Y` the long share of the book,
///   L_long  = L_max * (1 - s)        (longs, on their own equity)
///   L_short = L_max * s              (LPs, on their own equity)
/// The two sum to `L_max`. Whichever side holds more of the book has less leverage.
///
/// While `X_trader` and `Y` do not change, `dT/T = L_long * dlnS` integrates to a logistic:
///   T / (Y - T) = (T0 / LPE0) * (S / S0) ^ L_max
/// which gives the mark directly from the oracle ratio, however far the oracle has moved:
///   P(S) = P0 * Y * R / (LPE0 + T0 * R),   R = (S / S0) ^ L_max
/// The claim stays below `Y` for any finite oracle, so a gap in oracle updates cannot push the
/// book through zero, and the result is the same whether the book is touched once or a thousand
/// times on the way. `(S0, P0, X0, Y0)` is the anchor. Only a fill or a backing change writes it.
/// Everything is evaluated in log space, so a deep drawdown loses no state and recovers when the
/// oracle does.
///
/// Volatility decay. A mark that depends only on the oracle price is a derivative: it needs a
/// time term to be fair to both sides (the heat-equation condition `theta = -1/2 sigma^2 S^2 f''`).
/// For this book that is a decay rate, per year, of
///   kappa = 1/2 * sigma^2 * L_max * ( L_max * (1 - 2 s0) - 1 ),   s0 = T0 / Y0 at the anchor,
/// and the exponent becomes `e = L_max * ln(S / S0) - kappa * (t - t0)`. It is positive on thin-long
/// books (longs pay LPs), zero at s0 = 0.4 for 5x, and negative above (longs earn carry).
/// `sigmaRef` is one fixed annual volatility per market (WAD, calendar-time). 0 turns decay off.
contract RiskManager is Ownable {
    using SafeCast for uint256;
    using SafeCast for int256;

    uint256 public constant WAD = 1e18;
    int256 internal constant WAD_I = 1e18;
    int256 internal constant SECONDS_PER_YEAR = 365 days;

    /// @notice Buys are refused while the mark is below `startMark / MIN_PRICE_DIVISOR`.
    uint256 public constant MIN_PRICE_DIVISOR = 1e6;

    /// @notice A re-strike fires once the mark leaves `[strikeMark / RESTRIKE_DIVISOR,
    /// strikeMark * RESTRIKE_DIVISOR]`: below, a reverse split (longs down 99%); above, a forward
    /// split (the mark ran 100x, e.g. an empty or thin book on a rally). See `restrike`.
    uint256 public constant RESTRIKE_DIVISOR = 100;
    /// @dev `ln(type(uint128).max / 1e18)`, floored: a scaled `X` above this does not fit `Anchor.x`.
    int256 internal constant LN_X_MAX = 47276307437780177292;

    /// @notice Upper bound on `sigmaRef` (500% annual), a sanity check against a unit mistake.
    uint256 public constant MAX_SIGMA = 5e18;

    /// @dev Clamp on `L_max * ln(S / S0)` (as a real-number log). e^40 ~ 2.4e17.
    int256 internal constant EXPONENT_CAP = 40e18;
    /// @dev Bounds on ln(mark). Upper keeps the mark inside uint128, lower is far below 1 wei.
    int256 internal constant LN_MARK_MAX = 45e18;
    int256 internal constant LN_MARK_MIN = -100e18;

    error NotInitialized();
    error AlreadyInitialized();
    error InvalidPrice();
    error BelowMinPrice();
    error RestrikeNotDue();

    /// @dev Packed into three slots. Logs are real-number logs scaled by 1e18:
    /// `lnOracle = ln(S / 1)` for a WAD-scaled USD price, `lnMark = ln(P)` likewise.
    struct Anchor {
        uint128 oracle; // S0, oracle price at the anchor (WAD)
        int96 lnOracle; // ln(S0)
        uint32 timestamp; // t0, block time of the anchor
        int128 lnMark; // ln(P0), exact (the mark is carried here, not in `mark`)
        uint128 mark; // P0 in WAD, exp(lnMark) rounded. Returned verbatim at S == S0.
        uint128 x; // X_trader at the anchor (WAD)
        uint128 y; // Y at the anchor (WAD)
    }

    IOracle public immutable oracle;
    /// @notice Asymptotic maximum of the leverage curve. Set at construction.
    uint256 public immutable maxLeverage;
    /// @notice Reference annual volatility (WAD, calendar time) used for the decay term. 0 = off.
    uint256 public immutable sigmaRef;

    Anchor public anchor;
    /// @notice Mark floor for new buys. Derived at `initialize` from the starting mark.
    uint256 public minPrice;
    bool public initialized;
    /// @notice Mark at the last strike (the launch, or the last re-strike).
    uint256 public strikeMark;
    /// @notice Launch ratio `synthPrice / oraclePrice` (WAD). A re-strike sets the mark to
    /// `oracle * strikeRatio`, so the synth is quoted on the same scale it launched at.
    uint256 public strikeRatio;

    event Marked(uint256 pOracle, uint256 pTarget, uint256 leverage);
    /// @notice Re-strike: the mark went from `oldMark` to `newMark`, and trader balances (and
    /// `X_trader`) were multiplied by `scaleWad / 1e18`. Value and leverage are unchanged.
    event Restruck(uint256 pOracle, uint256 oldMark, uint256 newMark, int256 lnScale);
    /// @notice Empty-book re-peg: with no synth outstanding the mark is reset to the oracle.
    event Repegged(uint256 pOracle, uint256 oldMark, uint256 newMark);

    constructor(uint256 maxLeverage_, IOracle oracle_, uint256 sigmaRef_) Ownable(msg.sender) {
        if (maxLeverage_ == 0 || address(oracle_) == address(0)) revert InvalidPrice();
        if (sigmaRef_ > MAX_SIGMA) revert InvalidPrice();
        maxLeverage = maxLeverage_;
        oracle = oracle_;
        sigmaRef = sigmaRef_;
    }

    /// @notice One-shot. Empty book (`x = y = 0`); the mark starts equal to `synthPrice`.
    function initialize(uint256 oraclePrice, uint256 synthPrice) external onlyOwner {
        if (initialized) revert AlreadyInitialized();
        if (oraclePrice == 0 || synthPrice == 0) revert InvalidPrice();
        anchor = Anchor({
            oracle: oraclePrice.toUint128(),
            lnOracle: WadMath.lnWad(oraclePrice.toInt256()).toInt96(),
            timestamp: uint32(block.timestamp),
            lnMark: WadMath.lnWad(synthPrice.toInt256()).toInt128(),
            mark: synthPrice.toUint128(),
            x: 0,
            y: 0
        });
        _setStrike(synthPrice);
        strikeRatio = FullMath.mulDiv(synthPrice, WAD, oraclePrice);
        if (strikeRatio == 0) revert InvalidPrice();
        initialized = true;
        emit Marked(oraclePrice, synthPrice, 0);
    }

    // ─── mark ───────────────────────────────────────────────────────

    /// @notice Mark (synth price, WAD) at oracle price `pOracle`, from the current anchor.
    function markAt(uint256 pOracle) public view returns (uint256) {
        if (!initialized) revert NotInitialized();
        if (pOracle == 0) revert InvalidPrice();
        Anchor memory a = anchor;
        if (a.y == 0 || (pOracle == a.oracle && _isFresh(a))) return a.mark;
        (, , uint256 mark) = _projectMark(a, pOracle);
        return mark;
    }

    /// @notice Mark at the live oracle. If the oracle cannot answer (stale, paused), the
    /// anchored mark. Lens only: swaps and backing changes revert on a bad oracle.
    function markPrice() public view returns (uint256) {
        try oracle.price() returns (uint256 p) {
            if (p != 0) return markAt(p);
        } catch {}
        return markAt(anchor.oracle);
    }

    /// @notice Mark at the live oracle. Alias kept for frontends that read `lastTargetPrice`.
    /// It is not a stored value: it moves with the oracle between trades.
    function lastTargetPrice() external view returns (uint256) {
        return markPrice();
    }

    /// @notice Oracle price at the anchor.
    function lastOraclePrice() external view returns (uint256) {
        return anchor.oracle;
    }

    /// @notice `X_trader` and `Y` (WAD) the anchor was written with.
    function anchoredBook() external view returns (uint256 x, uint256 y) {
        Anchor memory a = anchor;
        return (a.x, a.y);
    }

    /// @notice Write a new anchor at oracle price `pOracle` with the post-trade book. The mark
    /// is unchanged by the trade itself: it is evaluated at `pOracle` from the old anchor first.
    /// @return mark The mark at `pOracle`, the price the trade settled at.
    function reanchor(uint256 pOracle, uint256 yUsdg, uint256 xTrader) external onlyOwner returns (uint256 mark) {
        if (!initialized) revert NotInitialized();
        if (pOracle == 0) revert InvalidPrice();
        Anchor memory a = anchor;

        int256 lnP;
        int256 lnS;
        if (pOracle == a.oracle && _isFresh(a)) {
            if (a.x == xTrader && a.y == yUsdg) return a.mark;
            (lnP, lnS, mark) = (a.lnMark, a.lnOracle, a.mark);
        } else if (a.y == 0) {
            // No backing: the mark is frozen and carried over exactly.
            (lnP, lnS, mark) = (a.lnMark, WadMath.lnWad(pOracle.toInt256()), a.mark);
        } else {
            (lnP, lnS, mark) = _projectMark(a, pOracle);
        }

        anchor = Anchor({
            oracle: pOracle.toUint128(),
            lnOracle: lnS.toInt96(),
            timestamp: uint32(block.timestamp),
            lnMark: lnP.toInt128(),
            mark: mark.toUint128(),
            x: xTrader.toUint128(),
            y: yUsdg.toUint128()
        });
        emit Marked(pOracle, mark, leverageAt(yUsdg, traderClaimAt(mark, xTrader)));
    }

    // ─── re-strike ──────────────────────────────────────────────────

    /// @notice True when the anchored mark has left `[strike / D, strike * D]` (D =
    /// `RESTRIKE_DIVISOR`) with longs outstanding. The owner then calls `restrike`.
    function restrikeDue() public view returns (bool) {
        if (!initialized) return false;
        Anchor memory a = anchor;
        if (a.x == 0) return false;
        uint256 m = a.mark;
        uint256 strike = strikeMark;
        if (m * RESTRIKE_DIVISOR >= strike && m <= strike * RESTRIKE_DIVISOR) return false;
        (int256 lnK, uint256 x) = _strikeScale(a);
        return lnK != 0 && x <= type(uint128).max;
    }

    /// @notice Split at the anchored oracle price. The mark moves from `P` to `P' = S * strikeRatio`
    /// and `X_trader` is multiplied by `k = P / P'` (below 1 after a wipeout, above 1 after a
    /// run-up), so the claim `X * P`, LP equity and both leverages are unchanged, and the mark's
    /// future path is exactly the old path divided by `k`. Call right after `reanchor` (the
    /// anchor is then at the live oracle). The owner (the hook) applies the same `k` to every
    /// token balance.
    /// @return lnK `ln k` (WAD); never 0.
    function restrike() external onlyOwner returns (int256 lnK) {
        if (!restrikeDue()) revert RestrikeNotDue();
        Anchor memory a = anchor;
        uint256 target = _strikeTarget(a);
        uint256 x;
        (lnK, x) = _strikeScale(a);
        _writeStrike(a, target, x);
        emit Restruck(a.oracle, a.mark, target, lnK);
        emit Marked(a.oracle, target, leverageAt(a.y, traderClaimAt(target, x)));
    }

    /// @notice True when the book has no longs (`X == 0`, so no claims) and the mark is off the
    /// oracle. An empty book's mark moves `L_max` times the oracle with nothing anchoring it; the
    /// owner re-pegs it so the first buyer enters at the underlying's price.
    function repegDue() public view returns (bool) {
        if (!initialized) return false;
        Anchor memory a = anchor;
        return a.x == 0 && a.mark != _strikeTarget(a);
    }

    function repeg() external onlyOwner {
        if (!repegDue()) revert RestrikeNotDue();
        Anchor memory a = anchor;
        uint256 target = _strikeTarget(a);
        _writeStrike(a, target, 0);
        emit Repegged(a.oracle, a.mark, target);
        emit Marked(a.oracle, target, leverageAt(a.y, 0));
    }

    function _writeStrike(Anchor memory a, uint256 target, uint256 x) internal {
        anchor = Anchor({
            oracle: a.oracle,
            lnOracle: a.lnOracle,
            timestamp: uint32(block.timestamp),
            lnMark: WadMath.lnWad(target.toInt256()).toInt128(),
            mark: target.toUint128(),
            x: uint128(x),
            y: a.y
        });
        _setStrike(target);
    }

    function _strikeTarget(Anchor memory a) internal view returns (uint256 target) {
        target = FullMath.mulDiv(a.oracle, strikeRatio, WAD);
        if (target == 0) target = 1;
    }

    /// @dev `ln k = ln P - ln P'` from the exact log mark (the stored mark is rounded to wei),
    /// and the scaled `X`, rounded up. `X * k` is taken in log space, `exp(ln X + ln k)`, so it
    /// keeps full relative precision at any depth (`expWad(ln k)` alone keeps only the digits of
    /// `k` above 1e-18). A result past `uint128` returns `type(uint128).max + 1`: not due.
    function _strikeScale(Anchor memory a) internal view returns (int256 lnK, uint256 x) {
        lnK = int256(a.lnMark) - WadMath.lnWad(_strikeTarget(a).toInt256());
        int256 lnX = WadMath.lnWad(uint256(a.x).toInt256()) + lnK;
        if (lnX > LN_X_MAX) return (lnK, uint256(type(uint128).max) + 1);
        x = uint256(WadMath.expWad(lnX)) + 1;
    }

    function _setStrike(uint256 mark) internal {
        strikeMark = mark;
        uint256 floor_ = mark / MIN_PRICE_DIVISOR;
        minPrice = floor_ == 0 ? 1 : floor_;
    }

    /// @dev Mark at `pOracle` from anchor `a`, never above `Y0 / X0` so the claim cannot exceed
    /// backing by rounding. Returns `ln P` consistent with the (possibly capped) mark.
    function _projectMark(Anchor memory a, uint256 pOracle)
        internal
        view
        returns (int256 lnP, int256 lnS, uint256 mark)
    {
        (lnP, lnS) = _project(a, pOracle);
        mark = uint256(WadMath.expWad(lnP));
        if (a.x != 0) {
            uint256 cap = FullMath.mulDiv(a.y, WAD, a.x);
            if (mark > cap) {
                mark = cap;
                lnP = WadMath.lnWad(int256(cap));
            }
        }
    }

    /// @dev `ln(P)` at `pOracle` from anchor `a`, plus `ln(pOracle)`.
    ///   no backing  (Y = 0):  frozen, `ln P = ln P0`
    ///   no longs    (X = 0):  `ln P = ln P0 + e`                       (leverage = L_max)
    ///   otherwise:            `ln P = ln P0 + ln Y + e - ln(LPE0 + T0 * exp(e))`
    /// with `e = L_max * ln(S / S0)` clamped to +-EXPONENT_CAP.
    function _project(Anchor memory a, uint256 pOracle) internal view returns (int256 lnP, int256 lnS) {
        lnS = WadMath.lnWad(pOracle.toInt256());
        lnP = a.lnMark;
        if (a.y == 0) return (lnP, lnS);

        int256 e = ((lnS - a.lnOracle) * maxLeverage.toInt256()) / WAD_I - _decay(a);
        if (e > EXPONENT_CAP) e = EXPONENT_CAP;
        if (e < -EXPONENT_CAP) e = -EXPONENT_CAP;

        if (a.x == 0) {
            lnP += e;
        } else {
            uint256 t = FullMath.mulDiv(a.x, a.mark, WAD);
            uint256 lpe = t >= a.y ? 1 : a.y - t;
            int256 lnT = WadMath.lnWad(int256(uint256(a.x))) + a.lnMark;
            int256 lnDen = WadMath.lnAddExp(WadMath.lnWad(int256(lpe)), lnT + e);
            lnP = a.lnMark + WadMath.lnWad(int256(uint256(a.y))) + e - lnDen;
        }

        if (lnP > LN_MARK_MAX) lnP = LN_MARK_MAX;
        if (lnP < LN_MARK_MIN) lnP = LN_MARK_MIN;
    }

    /// @dev True when the anchor was written at this block time (no decay has accrued), or
    /// decay is off, so an unchanged oracle price means an unchanged mark.
    function _isFresh(Anchor memory a) internal view returns (bool) {
        return sigmaRef == 0 || a.timestamp == uint32(block.timestamp);
    }

    /// @dev Exponent reduction `kappa * (t - t0)` (real-number log, scaled 1e18); negative when
    /// longs earn carry. `kappa` is evaluated at the anchor's long share `s0`.
    function _decay(Anchor memory a) internal view returns (int256) {
        uint256 sigma = sigmaRef;
        if (sigma == 0) return 0;
        uint256 dt = uint256(uint32(block.timestamp) - a.timestamp); // uint32 wraparound is intended
        if (dt == 0) return 0;

        int256 s0 = 0;
        if (a.x != 0) {
            uint256 t = FullMath.mulDiv(a.x, a.mark, WAD);
            s0 = t >= a.y ? WAD_I : int256(FullMath.mulDiv(t, WAD, a.y));
        }
        int256 m = maxLeverage.toInt256();
        // term = L_max * (1 - 2 s0) - 1   (WAD)
        int256 term = (m * (WAD_I - 2 * s0)) / WAD_I - WAD_I;
        int256 sigma2 = int256((sigma * sigma) / WAD);
        // kappa per year (WAD) = 1/2 * sigma^2 * L_max * term
        int256 kappa = (((sigma2 * m) / WAD_I) * term) / WAD_I / 2;
        return (kappa * int256(dt)) / SECONDS_PER_YEAR;
    }

    // ─── book accounting at an explicit mark ────────────────────────

    function traderClaimAt(uint256 mark, uint256 xTrader) public pure returns (uint256) {
        return FullMath.mulDiv(xTrader, mark, WAD);
    }

    function lpEquityAt(uint256 yUsdg, uint256 claim) public pure returns (uint256) {
        if (claim >= yUsdg) return 0;
        return yUsdg - claim;
    }

    /// @notice L = L_max * LPE / (LPE + T). LPE=0 (including empty book) → 0. T=0, LPE>0 → L_max.
    function leverageFromEquities(uint256 traderEquity, uint256 lpEquity_) public view returns (uint256) {
        if (lpEquity_ == 0) return 0;
        return FullMath.mulDiv(maxLeverage, lpEquity_, lpEquity_ + traderEquity);
    }

    /// @notice Long-side leverage for a book with backing `yUsdg` and claim `claim`.
    function leverageAt(uint256 yUsdg, uint256 claim) public view returns (uint256) {
        return leverageFromEquities(claim, lpEquityAt(yUsdg, claim));
    }

    /// @notice Short-side (LP) leverage on LP equity: `L_max * T / Y`.
    function shortLeverageAt(uint256 yUsdg, uint256 claim) public view returns (uint256) {
        if (yUsdg == 0) return 0;
        if (claim >= yUsdg) return maxLeverage;
        return FullMath.mulDiv(maxLeverage, claim, yUsdg);
    }

    // ─── live lenses (read the oracle) ──────────────────────────────

    function traderClaim(uint256 xTrader) public view returns (uint256) {
        return traderClaimAt(markPrice(), xTrader);
    }

    function lpEquity(uint256 yUsdg, uint256 xTrader) public view returns (uint256) {
        return lpEquityAt(yUsdg, traderClaim(xTrader));
    }

    function currentLeverage(uint256 yUsdg, uint256 xTrader) public view returns (uint256) {
        return leverageAt(yUsdg, traderClaim(xTrader));
    }

    // ─── buy gate ───────────────────────────────────────────────────

    /// @notice New buys are refused while the market is dormant (mark below `minPrice`).
    /// Sells and LP withdrawals are never gated. The market wakes with the oracle.
    function assertBuyAllowed(uint256 mark) external view {
        if (mark < minPrice) revert BelowMinPrice();
    }
}
