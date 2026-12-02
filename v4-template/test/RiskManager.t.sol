// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {RiskManager} from "../src/RiskManager.sol";
import {IOracle} from "../src/IOracle.sol";
import {MockOracle} from "./mocks/MockOracle.sol";

/// @notice The mark is a closed-form function of the live oracle from an anchor.
/// These tests pin the math, the PONSx5 incident, path independence, and dormancy.
contract RiskManagerTest is Test {
    uint256 internal constant WAD = 1e18;

    MockOracle internal oracle;
    RiskManager internal risk;

    function setUp() public {
        oracle = new MockOracle(200e18);
        risk = new RiskManager(5e18, IOracle(address(oracle)), 0);
        risk.initialize(200e18, 200e18);
    }

    // ─── initialize ─────────────────────────────────────────────────

    function test_initialize_markStartsAtSynthPrice() public view {
        assertEq(risk.markAt(200e18), 200e18);
        assertEq(risk.minPrice(), 200e18 / 1e6);
    }

    function test_initialize_minPriceDerivedFromStartingMark() public {
        RiskManager r = new RiskManager(5e18, IOracle(address(oracle)), 0);
        r.initialize(0.5e18, 0.5e18);
        assertEq(r.minPrice(), 0.5e18 / 1e6);
    }

    function test_initialize_minPriceNeverZero() public {
        RiskManager r = new RiskManager(5e18, IOracle(address(oracle)), 0);
        r.initialize(1, 5);
        assertEq(r.minPrice(), 1);
    }

    function test_initialize_onlyOnce() public {
        vm.expectRevert(RiskManager.AlreadyInitialized.selector);
        risk.initialize(200e18, 200e18);
    }

    function test_initialize_zeroReverts() public {
        RiskManager r = new RiskManager(5e18, IOracle(address(oracle)), 0);
        vm.expectRevert(RiskManager.InvalidPrice.selector);
        r.initialize(0, 1);
        vm.expectRevert(RiskManager.InvalidPrice.selector);
        r.initialize(1, 0);
    }

    function test_constructor_zeroArgsRevert() public {
        vm.expectRevert(RiskManager.InvalidPrice.selector);
        new RiskManager(0, IOracle(address(oracle)), 0);
        vm.expectRevert(RiskManager.InvalidPrice.selector);
        new RiskManager(5e18, IOracle(address(0)), 0);
    }

    function test_markAt_beforeInitializeReverts() public {
        RiskManager r = new RiskManager(5e18, IOracle(address(oracle)), 0);
        vm.expectRevert(RiskManager.NotInitialized.selector);
        r.markAt(200e18);
    }

    function test_markAt_zeroOracleReverts() public {
        vm.expectRevert(RiskManager.InvalidPrice.selector);
        risk.markAt(0);
    }

    // ─── no backing: frozen. no longs: full leverage ────────────────

    function test_emptyBook_markIsFrozen() public view {
        assertEq(risk.markAt(400e18), 200e18);
        assertEq(risk.markAt(50e18), 200e18);
    }

    function test_emptyBook_reanchorKeepsMark() public {
        uint256 m = risk.reanchor(400e18, 0, 0);
        assertEq(m, 200e18, "mark frozen with no backing");
        assertEq(risk.markAt(400e18), 200e18);
        assertEq(risk.lastOraclePrice(), 400e18);
    }

    function test_noLongs_markMovesAtMaxLeverage() public {
        risk.reanchor(200e18, 20_000e18, 0);
        // 10% up at 5x with no longs: P = P0 * 1.1^5
        uint256 expected = FullMath.mulDiv(200e18, _pow(1.1e18, 5), WAD);
        assertApproxEqRel(risk.markAt(220e18), expected, 1e6);
    }

    function test_noLongs_fractionalLeverage() public {
        RiskManager r = new RiskManager(2.5e18, IOracle(address(oracle)), 0);
        r.initialize(100e18, 1e18);
        r.reanchor(100e18, 1_000e18, 0);
        // 4x oracle at 2.5x leverage = 4^2.5 = 32
        assertApproxEqRel(r.markAt(400e18), 32e18, 1e6);
    }

    function test_markAt_atAnchorReturnsCachedMarkExactly() public {
        risk.reanchor(210e18, 20_000e18, 3e18);
        uint256 m = risk.markAt(210e18);
        (,,,, uint128 cached,,) = risk.anchor();
        assertEq(m, cached);
    }

    // ─── closed form against an independent reference ───────────────

    function test_closedForm_matchesReference() public {
        (uint256 y, uint256 x) = (21_000e18, 5e18);
        risk.reanchor(200e18, y, x);

        uint256[5] memory oracles = [uint256(120e18), 180e18, 200e18, 240e18, 700e18];
        for (uint256 i; i < oracles.length; ++i) {
            assertApproxEqRel(risk.markAt(oracles[i]), _reference(200e18, 200e18, y, x, oracles[i], 5), 1e8);
        }
    }

    function testFuzz_closedForm_matchesReference(uint256 xTokens, uint256 yExtra, uint256 moveBps) public {
        xTokens = bound(xTokens, 1e18, 1_000e18);
        uint256 y = FullMath.mulDiv(xTokens, 200e18, WAD) + bound(yExtra, 1e18, 100_000e18);
        moveBps = bound(moveBps, 2_000, 30_000); // 0.2x to 3x
        uint256 s1 = FullMath.mulDiv(200e18, moveBps, 10_000);

        risk.reanchor(200e18, y, xTokens);
        assertApproxEqRel(risk.markAt(s1), _reference(200e18, 200e18, y, xTokens, s1, 5), 1e9);
    }

    // ─── the PONSx5 incident ────────────────────────────────────────

    /// Book before the 7:35 AM buy: oracle 0.636497, mark 0.49685, 11.85 longs, ~$38.05 backing.
    /// The 60s TWAP then printed 0.406873 (-36%). One linear step at 4.23x gave -$0.26 and a
    /// 1 wei mark. The closed form gives ~$0.0615, the longs keep a small positive claim, and
    /// the book never leaves solvency.
    function test_incident_crashPrintMarksSmallNotZero() public {
        RiskManager r = new RiskManager(5e18, IOracle(address(oracle)), 0);
        r.initialize(0.636497e18, 0.49685e18);
        uint256 y = 38.05e18;
        uint256 x = 11.85e18;
        r.reanchor(0.636497e18, y, x);

        uint256 mark = r.markAt(0.406873e18);
        assertApproxEqRel(mark, 0.061538e18, 1e14, "closed-form mark");
        assertGt(mark, 1e12, "nowhere near 1 wei");

        uint256 claim = FullMath.mulDiv(x, mark, WAD);
        assertApproxEqRel(claim, 0.7292e18, 1e15, "longs keep ~12% of their claim");
        assertLt(claim, y);

        // The $2 buy fills at ~0.0615: ~32 tokens, not ~2e18.
        uint256 minted = FullMath.mulDiv(2e18, WAD, mark);
        assertApproxEqRel(minted, 32.5e18, 1e16);
        assertLt(minted, 100e18);
    }

    function test_incident_leverageOnPreTradeBookIsFourPointTwoThree() public {
        RiskManager r = new RiskManager(5e18, IOracle(address(oracle)), 0);
        r.initialize(0.636497e18, 0.49685e18);
        uint256 claim = FullMath.mulDiv(11.85e18, 0.49685e18, WAD);
        assertApproxEqRel(r.leverageAt(38.05e18, claim), 4.2263e18, 1e14);
        assertApproxEqRel(r.shortLeverageAt(38.05e18, claim), 0.7737e18, 1e15);
    }

    // ─── your examples: 50/50 book, price halves / doubles ──────────

    function test_halving_fiftyFiftyBook_longsLoseNearlyAllButNeverGoNegative() public {
        RiskManager r = _fiftyFifty();
        uint256 mark = r.markAt(5e18); // oracle 10 -> 5
        uint256 claim = FullMath.mulDiv(50e18, mark, WAD);
        // T/(Y-T) = 0.5^5 -> T = Y * 0.03125 / 1.03125
        assertApproxEqRel(claim, FullMath.mulDiv(100e18, 0.03125e18, 1.03125e18), 1e9);
        assertGt(claim, 0);
    }

    function test_doubling_fiftyFiftyBook_longsCapAtBackingNotAbove() public {
        RiskManager r = _fiftyFifty();
        uint256 mark = r.markAt(20e18); // oracle 10 -> 20
        uint256 claim = FullMath.mulDiv(50e18, mark, WAD);
        // T/(Y-T) = 2^5 = 32 -> T = Y * 32 / 33
        assertApproxEqRel(claim, FullMath.mulDiv(100e18, 32e18, 33e18), 1e9);
        assertLt(claim, 100e18, "claim must stay below backing");
        // The linear step would have paid 175 out of a 100 book.
    }

    function test_claimNeverExceedsBackingForAnyRally() public {
        RiskManager r = _fiftyFifty();
        uint256[6] memory oracles = [uint256(20e18), 100e18, 1_000e18, 100_000e18, 1e24, 1e30];
        for (uint256 i; i < oracles.length; ++i) {
            uint256 claim = FullMath.mulDiv(50e18, r.markAt(oracles[i]), WAD);
            assertLe(claim, 100e18, "claim > Y");
        }
    }

    // ─── path independence (the stale-oracle fix) ───────────────────

    function test_pathIndependence_oneHopEqualsManyHops() public {
        (uint256 y, uint256 x) = (21_000e18, 5e18);
        risk.reanchor(200e18, y, x);
        uint256 oneHop = risk.markAt(130e18);

        for (uint256 i = 1; i <= 10; ++i) {
            uint256 s = 200e18 - FullMath.mulDiv(70e18, i, 10);
            risk.reanchor(s, y, x);
        }
        assertEq(risk.lastOraclePrice(), 130e18);
        assertApproxEqRel(risk.markAt(130e18), oneHop, 1e9);
    }

    function test_pathIndependence_roundTripReturnsToStart() public {
        (uint256 y, uint256 x) = (21_000e18, 5e18);
        risk.reanchor(200e18, y, x);
        uint256 start = risk.markAt(200e18);

        risk.reanchor(90e18, y, x);
        risk.reanchor(310e18, y, x);
        risk.reanchor(200e18, y, x);
        assertApproxEqRel(risk.markAt(200e18), start, 1e9);
    }

    function test_pathIndependence_unsyncedGapEqualsSyncedPath() public {
        // The incident shape: -36% in one jump vs the same move in 36 small prints.
        RiskManager a = new RiskManager(5e18, IOracle(address(oracle)), 0);
        RiskManager b = new RiskManager(5e18, IOracle(address(oracle)), 0);
        a.initialize(100e18, 1e18);
        b.initialize(100e18, 1e18);
        a.reanchor(100e18, 1_000e18, 100e18);
        b.reanchor(100e18, 1_000e18, 100e18);

        uint256 jump = a.markAt(64e18);

        uint256 s = 100e18;
        for (uint256 i; i < 36; ++i) {
            s -= 1e18;
            b.reanchor(s, 1_000e18, 100e18);
        }
        assertApproxEqRel(b.markAt(64e18), jump, 1e10);
        assertGt(jump, 0);
    }

    // ─── dormancy: no absorbing floor, recovery returns ─────────────

    function test_dormant_buysBlockedBelowFloorSellsAndMarkStillWork() public {
        risk.reanchor(200e18, 20_000e18, 50e18);
        uint256 crashOracle = 200e18 / 20; // -95%
        uint256 mark = risk.markAt(crashOracle);
        assertLt(mark, risk.minPrice(), "below the floor");

        vm.expectRevert(RiskManager.BelowMinPrice.selector);
        risk.assertBuyAllowed(mark);

        // A wake-up print restores buys. Nothing was written, nothing was lost.
        assertGt(risk.markAt(200e18), risk.minPrice());
        risk.assertBuyAllowed(risk.markAt(200e18));
    }

    function test_dormant_recoversAfterBottomIsAnchored() public {
        risk.reanchor(200e18, 20_000e18, 50e18);
        uint256 start = risk.markAt(200e18);

        // Crash to the bottom, a trade re-anchors there, then a full recovery.
        risk.reanchor(200e18 / 20, 20_000e18, 50e18);
        assertLt(risk.markAt(200e18 / 20), risk.minPrice());
        risk.reanchor(200e18, 20_000e18, 50e18);
        assertApproxEqRel(risk.markAt(200e18), start, 1e9, "round trip through the bottom");
    }

    function test_dormant_extremeCrashNeverRevertsAndMarkStaysNonNegative() public {
        risk.reanchor(200e18, 20_000e18, 50e18);
        uint256[4] memory oracles = [uint256(1e18), 1e15, 1e9, 1];
        for (uint256 i; i < oracles.length; ++i) {
            uint256 m = risk.markAt(oracles[i]);
            assertLt(m, risk.minPrice());
            risk.reanchor(oracles[i], 20_000e18, 50e18); // does not revert
        }
        // Back at the old oracle the mark is positive and the call does not revert.
        risk.markAt(200e18);
    }

    // ─── leverage budget ────────────────────────────────────────────

    function test_leverageBudget_longPlusShortEqualsMax() public view {
        uint256 y = 100e18;
        uint256[5] memory claims = [uint256(0), 15e18, 50e18, 75e18, 99e18];
        for (uint256 i; i < claims.length; ++i) {
            uint256 sum = risk.leverageAt(y, claims[i]) + risk.shortLeverageAt(y, claims[i]);
            assertApproxEqAbs(sum, 5e18, 1, "long + short != Lmax");
        }
    }

    function test_leverageBudget_parityIsHalfEach() public view {
        assertEq(risk.leverageAt(100e18, 50e18), 2.5e18);
        assertEq(risk.shortLeverageAt(100e18, 50e18), 2.5e18);
    }

    function test_leverage_zeroTraderIsMax() public view {
        assertEq(risk.leverageAt(20_000e18, 0), 5e18);
    }

    function test_leverage_zeroLpIsZero() public view {
        assertEq(risk.leverageAt(20_000e18, 20_000e18), 0);
        assertEq(risk.leverageAt(0, 0), 0);
        assertEq(risk.shortLeverageAt(0, 0), 0);
    }

    function test_leverage_zeroSumDollars() public view {
        // T * L_long == LPE * L_short  (a long's gain is a short's loss)
        uint256 y = 100e18;
        uint256 t = 15e18;
        uint256 lpe = y - t;
        uint256 lhs = FullMath.mulDiv(t, risk.leverageAt(y, t), WAD);
        uint256 rhs = FullMath.mulDiv(lpe, risk.shortLeverageAt(y, t), WAD);
        assertApproxEqAbs(lhs, rhs, 1e3);
    }

    function test_claimAndEquityAreComplementary() public view {
        uint256 claim = risk.traderClaimAt(250e18, 4e18);
        assertEq(claim, 1_000e18);
        assertEq(risk.lpEquityAt(11_000e18, claim), 10_000e18);
        assertEq(risk.lpEquityAt(500e18, claim), 0);
    }

    // ─── live lens ──────────────────────────────────────────────────

    function test_lens_followsLiveOracle() public {
        risk.reanchor(200e18, 20_000e18, 0);
        oracle.set(220e18);
        assertEq(risk.markPrice(), risk.markAt(220e18));
        assertEq(risk.lastTargetPrice(), risk.markPrice());
        assertEq(risk.traderClaim(2e18), FullMath.mulDiv(2e18, risk.markAt(220e18), WAD));
    }

    function test_lens_staleOracleFallsBackToAnchorMark() public {
        risk.reanchor(200e18, 20_000e18, 0);
        oracle.setStale(true);
        assertEq(risk.markPrice(), 200e18);
    }

    // ─── access and no-ops ──────────────────────────────────────────

    function test_reanchor_onlyOwner() public {
        vm.prank(address(0xBAD));
        vm.expectRevert();
        risk.reanchor(210e18, 1e18, 0);
    }

    function test_reanchor_noOpWhenNothingChanged() public {
        risk.reanchor(210e18, 20_000e18, 3e18);
        bytes32 before = _anchorHash();
        (, uint256 m1,) = _markAndAnchor();
        vm.recordLogs();
        uint256 m = risk.reanchor(210e18, 20_000e18, 3e18);
        assertEq(vm.getRecordedLogs().length, 0, "no event on a no-op");
        assertEq(m, m1);
        assertEq(_anchorHash(), before, "anchor untouched");
    }

    function _anchorHash() internal view returns (bytes32) {
        (uint128 o, int96 lo, uint32 t, int128 lm, uint128 m, uint128 x, uint128 y) = risk.anchor();
        return keccak256(abi.encode(o, lo, t, lm, m, x, y));
    }

    function _markAndAnchor() internal view returns (bytes32, uint256, uint256) {
        (,,,, uint128 m,,) = risk.anchor();
        return (_anchorHash(), m, 0);
    }

    function test_reanchor_priceUnchangedByTrade() public {
        risk.reanchor(200e18, 20_000e18, 0);
        // A trade at oracle 230 settles at the mark for 230, then writes the new book.
        uint256 settled = risk.markAt(230e18);
        uint256 returned = risk.reanchor(230e18, 21_000e18, 4e18);
        assertEq(returned, settled);
        assertEq(risk.markAt(230e18), settled, "mark right after the trade is the settle price");
    }

    function test_backingChange_doesNotJumpTheMark() public {
        (uint256 y, uint256 x) = (21_000e18, 5e18);
        risk.reanchor(200e18, y, x);
        uint256 before = risk.markAt(250e18);
        risk.reanchor(250e18, y, x);
        // LP adds backing at the same oracle: mark unchanged, leverage rises.
        uint256 claim = risk.traderClaimAt(before, x);
        uint256 levBefore = risk.leverageAt(y, claim);
        risk.reanchor(250e18, y + 10_000e18, x);
        assertApproxEqRel(risk.markAt(250e18), before, 1e6);
        assertGt(risk.leverageAt(y + 10_000e18, claim), levBefore);
    }

    // ─── helpers ────────────────────────────────────────────────────

    function _fiftyFifty() internal returns (RiskManager r) {
        r = new RiskManager(5e18, IOracle(address(oracle)), 0);
        r.initialize(10e18, 1e18);
        // 50 tokens at mark 1.0 = $50 claim against $100 backing.
        r.reanchor(10e18, 100e18, 50e18);
    }

    /// @dev Independent of the contract: T' / (Y - T') = (T0 / LPE0) * ratio^n, P = T' / X.
    function _reference(uint256 s0, uint256 p0, uint256 y, uint256 x, uint256 s1, uint256 n)
        internal
        pure
        returns (uint256)
    {
        uint256 ratio = FullMath.mulDiv(s1, WAD, s0);
        uint256 r = _pow(ratio, n);
        uint256 t0 = FullMath.mulDiv(x, p0, WAD);
        uint256 lpe0 = y - t0;
        // P = P0 * Y * R / (LPE0 + T0 * R)
        uint256 den = lpe0 + FullMath.mulDiv(t0, r, WAD);
        return FullMath.mulDiv(FullMath.mulDiv(p0, y, den), r, WAD);
    }

    function _pow(uint256 base, uint256 n) internal pure returns (uint256 r) {
        r = WAD;
        for (uint256 i; i < n; ++i) {
            r = FullMath.mulDiv(r, base, WAD);
        }
    }
}
