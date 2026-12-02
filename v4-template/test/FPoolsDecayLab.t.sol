// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FPoolsHarness} from "./utils/FPoolsHarness.sol";

/// @notice Decay on through the real router path: time alone moves the mark, and every book
/// invariant still holds. Lab: sigma 60%, mark $200, LP 20,000 USDG, no fees.
contract FPoolsDecayLabTest is FPoolsHarness {
    function _sigmaRef() internal pure override returns (uint256) {
        return 0.6e18;
    }

    function setUp() public {
        _deployLab();
    }

    /// @dev Re-publish the same price so the oracle is fresh after a long warp.
    function _refreshOracle() internal {
        feed.set(200e8);
    }

    function test_thinBook_markDecaysWithTime_buysFillAtDecayedMark() public {
        _buy(trader, 1_000 * QUOTE_UNIT); // s ~ 4.8%
        uint256 markNow = risk.lastTargetPrice();

        vm.warp(block.timestamp + 30 days);
        _refreshOracle();
        uint256 markLater = risk.lastTargetPrice();
        assertLt(markLater, markNow, "longs pay LPs on a thin book");

        uint256 expected = lens.previewBuy(hook, 500 * QUOTE_UNIT);
        uint256 before = synth.balanceOf(attacker);
        _buy(attacker, 500 * QUOTE_UNIT);
        assertEq(synth.balanceOf(attacker) - before, expected, "fill at the decayed mark");
        assertBook();
    }

    function test_roundTrip_overTime_isZeroSum() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        uint256 bal = synth.balanceOf(trader);
        uint256 lpBefore = risk.lpEquity(hook.yPool(), hook.xTrader());
        uint256 cash = quoteToken.balanceOf(trader);

        vm.warp(block.timestamp + 60 days);
        _refreshOracle();
        _sell(trader, bal);

        uint256 proceeds = quoteToken.balanceOf(trader) - cash;
        assertLt(proceeds, 1_000 * QUOTE_UNIT, "decay cost the long");
        uint256 lpAfter = risk.lpEquity(hook.yPool(), hook.xTrader());
        assertEq(lpAfter + proceeds * 1e12, lpBefore + 1_000e18, "what the long lost, LPs kept");
        assertBook();
    }

    function test_balancedBook_longsEarnCarry() public {
        // s = 50%: 20,000 USDG of longs against 20,000 backing -> claim 20,000 of Y 40,000
        _buy(trader, 20_000 * QUOTE_UNIT);
        uint256 markNow = risk.lastTargetPrice();
        vm.warp(block.timestamp + 90 days);
        _refreshOracle();
        assertGt(risk.lastTargetPrice(), markNow, "above s = 0.4 the long side earns carry");
        assertBook();
    }

    function test_lpExitOnStaleOracle_usesDecayedMark() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        uint256 shares = hook.lpShares(lp) / 4;
        vm.warp(block.timestamp + MAX_STALENESS + 1 days); // oracle stale, time keeps decaying
        uint256 expected = lens.previewRemoveBacking(hook, shares);
        uint256 before = quoteToken.balanceOf(lp);
        vm.prank(lp);
        hook.removeBacking(shares);
        assertEq(quoteToken.balanceOf(lp) - before, expected);
        assertBook();
    }
}
