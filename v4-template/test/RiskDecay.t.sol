// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {RiskManager} from "../src/RiskManager.sol";
import {IOracle} from "../src/IOracle.sol";
import {WadMath} from "../src/WadMath.sol";
import {MockOracle} from "./mocks/MockOracle.sol";

/// @notice Volatility decay in the mark: kappa = 1/2 sigma^2 L (L (1 - 2 s0) - 1) per year.
/// Pins the formula, its sign change at s0 = 0.4 (5x), the time handling, and fairness:
/// over a driftless oracle the expected long claim stays at its start value.
contract RiskDecayTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant SIGMA = 0.6e18;
    uint256 internal constant Y = 100_000e18;

    MockOracle internal oracle;
    RiskManager internal risk;

    function setUp() public {
        vm.warp(1_800_000_000);
        oracle = new MockOracle(200e18);
        risk = _rm(5e18, SIGMA);
    }

    function _rm(uint256 lev, uint256 sigma) internal returns (RiskManager r) {
        r = new RiskManager(lev, IOracle(address(oracle)), sigma);
        r.initialize(200e18, 200e18);
    }

    /// @dev Anchor a book with long share `sBps` of Y at mark 200.
    function _book(RiskManager r, uint256 sBps) internal {
        uint256 x = (Y * sBps / 10_000) * WAD / 200e18;
        r.reanchor(200e18, Y, x);
    }

    // ─── formula ────────────────────────────────────────────────────

    function test_sigmaOff_markIsTimeIndependent() public {
        RiskManager r = _rm(5e18, 0);
        _book(r, 0);
        uint256 m0 = r.markAt(200e18);
        vm.warp(block.timestamp + 365 days);
        assertEq(r.markAt(200e18), m0);
        assertEq(r.markAt(220e18), r.markAt(220e18));
    }

    function test_noLongs_decaysAsPowerPerp() public {
        _book(risk, 0);
        vm.warp(block.timestamp + 365 days);
        // kappa = 1/2 * 0.36 * 5 * 4 = 3.6 per year
        uint256 expected = uint256(WadMath.expWad(WadMath.lnWad(200e18) - 3.6e18));
        assertApproxEqRel(risk.markAt(200e18), expected, 1e12);
    }

    function test_longShareFortyPercent_decayIsZeroAtFiveX() public {
        _book(risk, 4000);
        vm.warp(block.timestamp + 365 days);
        assertApproxEqRel(risk.markAt(200e18), 200e18, 1e12);
    }

    function test_longShareFiftyPercent_longsEarnCarry() public {
        _book(risk, 5000);
        vm.warp(block.timestamp + 365 days);
        // kappa = 1/2 * 0.36 * 5 * (5*0 - 1) = -0.9 ; u = e^0.9 ; T = Y u/(1+u) ; P = 200 T / T0
        int256 u = WadMath.expWad(0.9e18);
        uint256 t = FullMath.mulDiv(Y, uint256(u), WAD + uint256(u));
        uint256 expected = FullMath.mulDiv(200e18, t, Y / 2);
        assertApproxEqRel(risk.markAt(200e18), expected, 1e12);
        assertGt(risk.markAt(200e18), 200e18);
    }

    function test_decayAccruesLinearlyInTime() public {
        _book(risk, 0);
        vm.warp(block.timestamp + 30 days);
        uint256 m30 = risk.markAt(200e18);
        vm.warp(block.timestamp + 30 days);
        uint256 m60 = risk.markAt(200e18);
        // ln P falls by the same amount each month at an unchanged anchor
        int256 d1 = WadMath.lnWad(200e18) - WadMath.lnWad(int256(m30));
        int256 d2 = WadMath.lnWad(int256(m30)) - WadMath.lnWad(int256(m60));
        assertApproxEqRel(uint256(d1), uint256(d2), 1e12);
    }

    function test_claimStaysBelowBacking_underLongCarry() public {
        _book(risk, 9000);
        vm.warp(block.timestamp + 50 * 365 days);
        uint256 x = Y * 9000 / 10_000 * WAD / 200e18;
        assertLe(risk.traderClaimAt(risk.markAt(200e18), x), Y);
        assertLe(risk.traderClaimAt(risk.markAt(900e18), x), Y);
    }

    function test_reanchorAfterTime_carriesTheDecayedMark() public {
        _book(risk, 0);
        vm.warp(block.timestamp + 90 days);
        uint256 before = risk.markAt(200e18);
        uint256 returned = risk.reanchor(200e18, Y, 10e18);
        assertEq(returned, before, "settles at the decayed mark");
        assertEq(risk.markAt(200e18), before, "anchor now carries it");
        (,, uint32 t0,,,,) = risk.anchor();
        assertEq(t0, uint32(block.timestamp));
    }

    function test_decayDoesNotApplyToEmptyBook() public {
        // Y = 0 freezes the mark even with time passing
        vm.warp(block.timestamp + 365 days);
        assertEq(risk.markAt(200e18), 200e18);
    }

    function test_staleOracleLens_usesDecayedMarkAtLastFreshOracle() public {
        _book(risk, 0);
        oracle.setStale(true);
        vm.warp(block.timestamp + 30 days);
        assertEq(risk.markPrice(), risk.markAt(200e18));
        assertLt(risk.markPrice(), 200e18);
    }

    function test_constructor_rejectsAbsurdSigma() public {
        vm.expectRevert(RiskManager.InvalidPrice.selector);
        new RiskManager(5e18, IOracle(address(oracle)), 5e18 + 1);
    }

    // ─── fairness: E[T] is conserved under a driftless oracle ────────

    /// @dev Binomial lattice for a driftless lognormal oracle over `days_`. Only the terminal
    /// price matters (the mark is path independent), so a 1-D lattice suffices.
    function _expectedClaim(RiskManager r, uint256 sBps, uint256 days_) internal returns (uint256 meanT, uint256 t0) {
        _book(r, sBps);
        uint256 x = (Y * sBps / 10_000) * WAD / 200e18;
        t0 = FullMath.mulDiv(x, 200e18, WAD);
        vm.warp(block.timestamp + days_ * 1 days);
        meanT = _latticeMean(r, x, days_);
    }

    function _latticeMean(RiskManager r, uint256 x, uint256 days_) internal view returns (uint256) {
        uint256 n = 40;
        uint256 tYears = (days_ * WAD) / 365;
        uint256 step = (SIGMA * Math.sqrt((tYears / n) * WAD)) / WAD;
        int256 drift = -int256((SIGMA * SIGMA / WAD) * tYears / WAD) / 2;

        uint256 w = 1e30 / (uint256(1) << n); // C(n,0) / 2^n at 1e30 scale
        uint256 acc;
        uint256 wSum;
        for (uint256 k; k <= n; ++k) {
            acc += w * _claimAtLatticeNode(r, x, step, drift, k, n);
            wSum += w;
            w = (w * (n - k)) / (k + 1);
        }
        return acc / wSum;
    }

    function _claimAtLatticeNode(RiskManager r, uint256 x, uint256 step, int256 drift, uint256 k, uint256 n)
        internal
        view
        returns (uint256)
    {
        int256 lnS = WadMath.lnWad(200e18) + int256(step) * (2 * int256(k) - int256(n)) + drift;
        return FullMath.mulDiv(x, r.markAt(uint256(WadMath.expWad(lnS))), WAD);
    }

    function test_fairness_decayKeepsExpectedClaim_thinBook() public {
        (uint256 mean, uint256 t0) = _expectedClaim(risk, 500, 30);
        assertApproxEqRel(mean, t0, 0.03e18, "5% book, 30d, with decay");
    }

    function test_fairness_decayKeepsExpectedClaim_midBooks() public {
        (uint256 mean, uint256 t0) = _expectedClaim(risk, 2500, 30);
        assertApproxEqRel(mean, t0, 0.03e18, "25% book");
        RiskManager r2 = _rm(5e18, SIGMA);
        (mean, t0) = _expectedClaim(r2, 5000, 30);
        assertApproxEqRel(mean, t0, 0.03e18, "50% book");
        RiskManager r3 = _rm(5e18, SIGMA);
        (mean, t0) = _expectedClaim(r3, 8000, 30);
        assertApproxEqRel(mean, t0, 0.03e18, "80% book");
    }

    function test_fairness_withoutDecay_thinBookLongsGainOnAverage() public {
        // Documents the gap decay closes: no sigmaRef means longs win ~25% of notional per month
        // on a 5% book at 60% vol. Lattice vol comes from SIGMA.
        RiskManager r0 = _rm(5e18, 0);
        (uint256 mean, uint256 t0) = _expectedClaim(r0, 500, 30);
        assertGt(mean, t0 + t0 / 10, "undecayed mark pays longs from LPs");
    }
}
