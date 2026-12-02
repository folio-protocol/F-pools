// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {FPoolsHarness} from "./utils/FPoolsHarness.sol";
import {FPoolsHook} from "../src/FPoolsHook.sol";
import {FPoolsHookFlags} from "../src/FPoolsHookFlags.sol";
import {OracleAdapter} from "../src/OracleAdapter.sol";

/// @notice Dynamic fees on the long share s = T / Y, plus LP exit on a stale oracle.
/// Config: 30 bps swap (50% to protocol), 10 bps mint/redeem, band 20%-60%, up to +100 bps.
/// Lab start: mark $200, first LP 20,000 USDG, no longs (s = 0).
contract FPoolsBandFeesTest is FPoolsHarness {
    uint256 internal constant BPS = 10_000;

    function _feeConfig() internal view override returns (FPoolsHook.FeeConfig memory) {
        return FPoolsHook.FeeConfig({
            swapFeeBps: 30,
            protocolFeeBps: 5000,
            mintFeeBps: 10,
            redeemFeeBps: 10,
            bandLowBps: 2000,
            bandHighBps: 6000,
            maxSurchargeBps: 100,
            owner: address(this),
            protocol: address(protocolCfg),
            poolFee: 3000,
            tickSpacing: 60,
            ageFeeMilliBps: 0,
            maxAgeSurchargeBps: 0
        });
    }

    function _treasury() internal pure override returns (address) {
        return address(0x7EA);
    }

    function setUp() public {
        _deployLab();
    }

    // ─── swaps ──────────────────────────────────────────────────────

    function test_buyThatStaysBelowHighEdge_paysBaseFee() public {
        assertEq(lens.feeBps(hook, 0, 1_000 * QUOTE_UNIT), 30);
        _buy(trader, 1_000 * QUOTE_UNIT);
        assertEq(hook.accruedProtocolFees(), 1.5e6, "50% of 3 USDG");
        assertBook();
    }

    function test_buyThatLandsAboveBand_paysSurchargeOnAboveBandPortion() public {
        // s after = 40,000 / 60,000 = 66.66% -> (6666 - 6000) * 100 / 4000 = 16 bps
        assertEq(lens.feeBps(hook, 0, 40_000 * QUOTE_UNIT), 46);
        _buy(trader, 40_000 * QUOTE_UNIT);
        // fee = ceil(40,000 * 46 / 10,000) = 184 USDG, protocol 50%
        assertEq(hook.accruedProtocolFees(), 92 * QUOTE_UNIT);
        assertBook();
    }

    function test_whaleIsNotCapped_butPaysMore() public {
        // Nearly all-long: s after ~ 99%. Surcharge approaches the 100 bps max.
        uint256 fee = lens.feeBps(hook, 0, 900_000 * QUOTE_UNIT);
        assertGt(fee, 30 + 90);
        assertLe(fee, 130);
        _buy(trader, 900_000 * QUOTE_UNIT); // allowed
        assertBook();
    }

    function test_sellPushingBelowBand_paysSurcharge_sellTowardBandDoesNot() public {
        _buy(trader, 10_000 * QUOTE_UNIT); // s ~ 33%
        // A small sell leaves s above the low edge: base fee.
        assertEq(lens.feeBps(hook, 1, 100 * QUOTE_UNIT), 30);
        // Selling nearly everything leaves s ~ 0: full surcharge.
        assertEq(lens.feeBps(hook, 1, 9_990 * QUOTE_UNIT), 130);
    }

    function test_sellExactIn_chargesSurchargeAtFill() public {
        _buy(trader, 1_000 * QUOTE_UNIT); // s ~ 4.8% (below band already)
        uint256 bal = synth.balanceOf(trader);
        uint256 expected = lens.previewSell(hook, bal);
        uint256 before = quoteToken.balanceOf(trader);
        _sell(trader, bal);
        uint256 got = quoteToken.balanceOf(trader) - before;
        assertEq(got, expected, "preview == fill");
        // gross ~ 1,000 less 130 bps
        uint256 gross = 997 * QUOTE_UNIT; // claim from the net buy
        assertEq(got, gross - FullMath.mulDivRoundingUp(gross, 130, BPS));
        assertBook();
    }

    function test_previewBuyMatchesFillWithSurcharge() public {
        uint256 amount = 40_000 * QUOTE_UNIT;
        uint256 expected = lens.previewBuy(hook, amount);
        _buy(trader, amount);
        assertEq(synth.balanceOf(trader), expected);
    }

    // ─── LP flow ────────────────────────────────────────────────────

    function test_lpAddBelowBand_surchargeStaysInBacking() public {
        uint256 yBefore = hook.backing();
        uint256 totalBefore = hook.totalShares();
        (uint256 previewShares,) = lens.previewAddBacking(hook, 10_000 * QUOTE_UNIT);

        vm.prank(lp2);
        uint256 shares = hook.addBacking(10_000 * QUOTE_UNIT);

        // mint fee 10 USDG (protocol) + band surcharge 100 USDG (existing LPs)
        assertEq(shares, previewShares);
        assertEq(shares, 9_890e18, "shares for 10,000 - 10 - 100");
        assertEq(hook.accruedProtocolFees(), 10 * QUOTE_UNIT);
        assertEq(hook.backing(), yBefore + 10_000 * QUOTE_UNIT - 10 * QUOTE_UNIT);
        // existing LP equity per share rose by the surcharge
        uint256 eq = risk.lpEquity(hook.yPool(), hook.xTrader());
        assertGt(FullMath.mulDiv(eq, 1e18, hook.totalShares()), 1e18);
        assertEq(totalBefore + shares, hook.totalShares());
        assertBook();
    }

    function test_lpAddInsideBand_noSurcharge() public {
        _buy(trader, 10_000 * QUOTE_UNIT); // s ~ 33%
        uint256 supply = hook.totalShares();
        uint256 eq = risk.lpEquity(hook.yPool(), hook.xTrader());
        vm.prank(lp2);
        uint256 shares = hook.addBacking(1_000 * QUOTE_UNIT);
        // after: s ~ 31%, inside the band: mint fee only
        uint256 net = (1_000 * QUOTE_UNIT - FullMath.mulDivRoundingUp(1_000 * QUOTE_UNIT, 10, BPS)) * 1e12;
        assertEq(shares, FullMath.mulDiv(net, supply, eq));
    }

    function test_lpExitAboveBand_paysSurcharge_staysForRemainingLps() public {
        _buy(trader, 40_000 * QUOTE_UNIT); // s ~ 66%
        uint256 shares = hook.lpShares(lp) / 10;
        uint256 eq = risk.lpEquity(hook.yPool(), hook.xTrader());
        uint256 gross = FullMath.mulDiv(shares, eq, hook.totalShares()) / 1e12;
        uint256 expected = lens.previewRemoveBacking(hook, shares);

        uint256 before = quoteToken.balanceOf(lp);
        vm.prank(lp);
        uint256 out = hook.removeBacking(shares);
        assertEq(out, expected);
        assertEq(quoteToken.balanceOf(lp) - before, out);
        // more than the 10 bps base fee was taken, and it stayed in Y
        assertLt(out, gross - FullMath.mulDivRoundingUp(gross, 10, BPS));
        assertEq(hook.backing() * 1e12, hook.yPool());
        assertBook();
    }

    function test_lastLpExit_notSurcharged() public {
        _buy(trader, 40_000 * QUOTE_UNIT);
        uint256 shares = hook.lpShares(lp);
        // everything out: yAfter would be ~ T, s ~ 100%, but exiting >= Y is exempt only at 0;
        // the exit must still succeed.
        vm.prank(lp);
        hook.removeBacking(shares);
        assertBook();
    }

    // ─── configuration ──────────────────────────────────────────────

    function _tryDeploy(FPoolsHook.FeeConfig memory cfg) internal returns (bool ok, bytes4 sel) {
        bytes memory creation = abi.encodePacked(
            vm.getCode("FPoolsHook.sol:FPoolsHook"),
            abi.encode(poolManager, synth, oracle, risk, quoteToken, cfg)
        );
        address where = address(uint160(uint256(FPoolsHookFlags.permissionFlags()) ^ (0x7777 << 144)));
        vm.etch(where, creation);
        bytes memory ret;
        (ok, ret) = where.call("");
        if (!ok && ret.length >= 4) sel = bytes4(ret);
    }

    function test_constructor_rejectsBadBandOrOverCap() public {
        FPoolsHook.FeeConfig memory cfg = _feeConfig();
        cfg.bandLowBps = 6000;
        cfg.bandHighBps = 6000; // low must be below high
        (bool ok, bytes4 sel) = _tryDeploy(cfg);
        assertFalse(ok);
        assertEq(sel, FPoolsHook.InvalidBand.selector);

        cfg = _feeConfig();
        cfg.bandHighBps = 10_001;
        (ok, sel) = _tryDeploy(cfg);
        assertFalse(ok);
        assertEq(sel, FPoolsHook.InvalidBand.selector);

        cfg = _feeConfig();
        cfg.maxSurchargeBps = 971; // 30 + 971 > 1000
        (ok, sel) = _tryDeploy(cfg);
        assertFalse(ok);
        assertEq(sel, FPoolsHook.FeeTooHigh.selector);
    }

    // ─── stale oracle: LP exit on the last fresh mark ───────────────

    function test_staleOracle_lpCanExitAtLastFreshMark_swapsAndAddsRevert() public {
        _buy(trader, 10_000 * QUOTE_UNIT);
        feed.set(220e8);
        hook.sync(); // anchor at the last fresh print
        uint256 markFresh = risk.lastTargetPrice();

        vm.warp(block.timestamp + MAX_STALENESS + 1);
        vm.expectRevert(OracleAdapter.StalePrice.selector);
        oracle.price();

        // swaps and adds still revert
        vm.expectRevert();
        _buy(trader, QUOTE_UNIT);
        vm.expectRevert(OracleAdapter.StalePrice.selector);
        vm.prank(lp2);
        hook.addBacking(QUOTE_UNIT);

        // LP exit works, priced at the last fresh mark
        assertEq(risk.markPrice(), markFresh, "lens falls back to anchor");
        uint256 shares = hook.lpShares(lp) / 2;
        uint256 expected = lens.previewRemoveBacking(hook, shares);
        assertGt(expected, 0);
        uint256 before = quoteToken.balanceOf(lp);
        vm.prank(lp);
        hook.removeBacking(shares);
        assertEq(quoteToken.balanceOf(lp) - before, expected);
        assertEq(risk.markPrice(), markFresh, "exit does not move the mark");
        assertBook();
    }
}
