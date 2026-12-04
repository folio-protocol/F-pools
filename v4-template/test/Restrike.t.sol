// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {FPoolsHarness} from "./utils/FPoolsHarness.sol";
import {FPoolsHook} from "../src/FPoolsHook.sol";
import {FPoolsToken} from "../src/FPoolsToken.sol";
import {RiskManager} from "../src/RiskManager.sol";
import {WadMath} from "../src/WadMath.sol";

/// @notice Calls `hook.sync()` while the PoolManager is unlocked. A re-strike must not fire there.
contract SyncWhileUnlocked is IUnlockCallback {
    IPoolManager public immutable pm;
    FPoolsHook public immutable hook;

    constructor(IPoolManager pm_, FPoolsHook hook_) {
        pm = pm_;
        hook = hook_;
    }

    function run() external {
        pm.unlock("");
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        hook.sync();
        return "";
    }
}

/// @notice Re-strike (reverse split) on a 500x book: after a wipeout the mark resets to the
/// underlying's price and balances shrink by the same factor; value and leverage are unchanged.
contract RestrikeTest is FPoolsHarness {
    function _maxLeverage() internal pure override returns (uint256) {
        return 500e18;
    }

    function setUp() public {
        _deployLab();
    }

    /// @dev Split factor of re-strike `e` (WAD).
    function _k(uint256 e) internal view returns (uint256) {
        return uint256(WadMath.expWad(synth.cumLnScale(e) - synth.cumLnScale(e - 1)));
    }

    function _value(address who) internal view returns (uint256) {
        return FullMath.mulDiv(synth.balanceOf(who), risk.markPrice(), WAD);
    }

    struct Book {
        uint256 claim;
        uint256 lpEquity;
        uint256 lev;
        uint256 value;
    }

    function _book() internal view returns (Book memory b) {
        uint256 x = hook.xTrader();
        uint256 y = hook.yPool();
        b.claim = risk.traderClaim(x);
        b.lpEquity = risk.lpEquity(y, x);
        b.lev = risk.currentLeverage(y, x);
        b.value = _value(trader);
    }

    function test_noRestrikeOnSmallMove() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        _setOracle(1998e7); // -0.1%: 500x mark down ~40%, far above the 1% trigger
        assertFalse(risk.restrikeDue());
        assertEq(synth.epoch(), 0);
        assertBook();
    }

    function test_wipeoutRestrikesOnSync_valueAndLeverageUnchanged() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        assertEq(risk.strikeMark(), 200e18);

        feed.set(198e8); // -1%: 500x mark falls below 1% of the strike
        assertLt(risk.markPrice() * risk.RESTRIKE_DIVISOR(), risk.strikeMark(), "should be wiped");
        Book memory before = _book();
        uint256 balBefore = synth.balanceOf(trader);

        hook.sync();

        assertEq(synth.epoch(), 1, "re-strike did not fire");
        assertEq(risk.markPrice(), 198e18, "mark not reset to the oracle");
        assertEq(risk.strikeMark(), 198e18);
        assertEq(risk.minPrice(), 198e18 / risk.MIN_PRICE_DIVISOR());
        assertFalse(risk.restrikeDue());

        uint256 k = _k(1);
        assertLt(k, WAD / 100);
        // `k` as a WAD integer keeps only its digits above 1e-18; the token multiplies in log
        // space, so compare to `k` at that precision.
        assertApproxEqRel(synth.balanceOf(trader), FullMath.mulDiv(balBefore, k, WAD), 1e18 / k + 1, "balance not scaled by k");

        Book memory afterB = _book();
        assertApproxEqRel(afterB.claim, before.claim, 1e9, "claim changed");
        assertApproxEqAbs(afterB.lpEquity, before.lpEquity, 1e9, "LP equity changed");
        assertApproxEqRel(afterB.lev, before.lev, 1e9, "leverage changed");
        assertApproxEqRel(afterB.value, before.value, 1e9, "holder value changed");
        assertBook();
    }

    function test_restrikeReopensBuysNearOracle() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        _setOracle(190e8); // -5%: mark ~e^-25 of strike; buys would be refused without a re-strike
        assertEq(synth.epoch(), 1);

        uint256 before = synth.balanceOf(attacker);
        _buy(attacker, 190 * QUOTE_UNIT);
        assertEq(synth.balanceOf(attacker) - before, 1e18, "1 token should cost ~the oracle price");
        assertBook();
    }

    /// @dev The re-strike only changes units: the mark's future path is the old path / k, so a
    /// holder's value at any later oracle price is what it would have been without it.
    function test_futurePathIsOldPathOverK() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        uint256 s2 = 199e18;
        uint256 oldMarkAtS2 = risk.markAt(s2); // decay off: path independent while X, Y fixed
        uint256 oldValueAtS2 = FullMath.mulDiv(synth.balanceOf(trader), oldMarkAtS2, WAD);

        _setOracle(198e8);
        assertEq(synth.epoch(), 1);
        uint256 k = _k(1);

        uint256 newMarkAtS2 = risk.markAt(s2);
        assertApproxEqRel(newMarkAtS2, FullMath.mulDiv(oldMarkAtS2, WAD, k), 1e9, "path != old / k");
        uint256 newValueAtS2 = FullMath.mulDiv(synth.balanceOf(trader), newMarkAtS2, WAD);
        assertApproxEqRel(newValueAtS2, oldValueAtS2, 1e9, "P&L path changed");
    }

    function test_sellAfterRestrikePaysTheSameUsdg() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        uint256 quoteBefore = quoteToken.balanceOf(trader);
        feed.set(198e8); // -1%: ~99.3% loss, a few dollars left
        uint256 valueBefore = _value(trader) / hook.quoteScale();

        hook.sync();
        assertEq(synth.epoch(), 1);
        _sell(trader, synth.balanceOf(trader));

        assertApproxEqAbs(quoteToken.balanceOf(trader) - quoteBefore, valueBefore, 1, "sell after re-strike");
        assertBook();
    }

    function test_noRestrikeWhilePoolManagerUnlocked() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        feed.set(198e8);
        SyncWhileUnlocked caller = new SyncWhileUnlocked(poolManager, hook);
        caller.run();
        assertEq(synth.epoch(), 0, "re-strike fired inside an unlock");
        assertTrue(risk.restrikeDue());

        hook.sync();
        assertEq(synth.epoch(), 1);
    }

    function test_backingChangeAlsoRestrikes() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        feed.set(198e8);
        vm.prank(lp2);
        hook.addBacking(1_000 * QUOTE_UNIT);
        assertEq(synth.epoch(), 1);
        assertBook();
    }

    function test_repeatedWipeouts() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        _setOracle(198e8);
        _buy(trader, 1_000 * QUOTE_UNIT);
        _setOracle(196e8);
        assertEq(synth.epoch(), 2);
        assertEq(risk.markPrice(), 196e18);

        // Lazy balances settle correctly on transfer after two epochs.
        uint256 bal = synth.balanceOf(trader);
        vm.prank(trader);
        synth.transfer(attacker, bal / 2);
        assertEq(synth.balanceOf(trader) + synth.balanceOf(attacker), bal);
        assertBook();
    }

    // ─── upward: forward split ──────────────────────────────────────

    /// @dev Thin long side on a rally: NVDA +1.5% runs the 500x mark ~180x. A forward split
    /// resets it to the oracle and multiplies balances; value and leverage are unchanged.
    function test_runupForwardSplits() public {
        _buy(trader, 100 * QUOTE_UNIT);
        uint256 balBefore = synth.balanceOf(trader);
        feed.set(203e8);
        assertGt(risk.markPrice(), risk.strikeMark() * risk.RESTRIKE_DIVISOR(), "should have run away");
        Book memory before = _book();

        hook.sync();

        assertEq(synth.epoch(), 1, "forward split did not fire");
        assertEq(risk.markPrice(), 203e18);
        uint256 k = _k(1);
        assertGt(k, 100 * WAD);
        assertApproxEqRel(synth.balanceOf(trader), FullMath.mulDiv(balBefore, k, WAD), 1e6, "balance not scaled up");
        Book memory afterB = _book();
        assertApproxEqRel(afterB.value, before.value, 1e9, "value changed");
        assertApproxEqRel(afterB.claim, before.claim, 1e9, "claim changed");
        assertApproxEqAbs(afterB.lpEquity, before.lpEquity, 1e9, "LP equity changed");
        assertApproxEqRel(afterB.lev, before.lev, 1e9, "leverage changed");
        assertBook();

        // A $203 buy gets ~1 token again (before the split it would have got ~0.0055).
        uint256 b0 = synth.balanceOf(attacker);
        _buy(attacker, 203 * QUOTE_UNIT);
        assertEq(synth.balanceOf(attacker) - b0, 1e18);
    }

    function test_alternatingSplitsPreserveValue() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        uint256 v0 = FullMath.mulDiv(synth.balanceOf(trader), risk.markAt(198e18), WAD);
        _setOracle(198e8); // wipe: reverse split
        assertEq(synth.epoch(), 1);
        assertApproxEqRel(_value(trader), v0, 1e9);

        uint256 v1 = FullMath.mulDiv(synth.balanceOf(trader), risk.markAt(2011e17), WAD);
        _setOracle(2011e7); // +1.6% on a now-thin long side: forward split
        assertEq(synth.epoch(), 2);
        assertApproxEqRel(_value(trader), v1, 1e9);
        assertBook();

        // The holder can still sell everything; X floors at 0 and the book re-pegs.
        _sell(trader, synth.balanceOf(trader));
        _setOracle(2015e7);
        assertEq(risk.markPrice(), 2015e17, "empty book not re-pegged");
    }

    // ─── empty book: re-peg ─────────────────────────────────────────

    function test_emptyBookRepegsToOracle() public {
        feed.set(201e8); // +0.5%: an empty 500x book's mark would run ~12x
        assertGt(risk.markPrice(), 2_000e18);
        hook.sync();
        assertEq(risk.markPrice(), 201e18, "not re-pegged");
        assertEq(synth.epoch(), 0, "a re-peg is not a split");
        _buy(trader, 201 * QUOTE_UNIT);
        assertEq(synth.balanceOf(trader), 1e18, "first buyer enters at the oracle price");
        assertBook();
    }

    function test_noRepegWithLongsOutstanding() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        _setOracle(1999e7); // small move, inside the band
        assertFalse(risk.repegDue());
        assertTrue(risk.markPrice() != 1999e17);
    }

    function test_onlyHookCanRestrike() public {
        vm.expectRevert();
        risk.restrike();
        vm.expectRevert(FPoolsToken.NotMinter.selector);
        synth.restrike(1e17);
    }

    /// @dev Oracle anywhere in -50% .. +3%: down moves reverse-split, run-ups forward-split.
    function testFuzz_restrikePreservesValue(uint256 buyUsdg, uint256 dropBps) public {
        buyUsdg = bound(buyUsdg, 10, 15_000);
        dropBps = bound(dropBps, 0, 5_300); // -50% .. +3%
        _buy(trader, buyUsdg * QUOTE_UNIT);
        feed.set(int256(200e8 * (15_000 - dropBps) / 10_000) - 100e8);
        uint256 m = risk.markPrice();
        bool due = m * risk.RESTRIKE_DIVISOR() < risk.strikeMark() || m > risk.strikeMark() * risk.RESTRIKE_DIVISOR();
        Book memory before = _book();

        hook.sync();

        assertEq(synth.epoch(), due ? 1 : 0);
        Book memory afterB = _book();
        // Relative where there is value; within dust (1e-6 USD) where the wipe left none.
        assertApproxEqAbs(afterB.value, before.value, before.value / 1e9 + 1e12, "value");
        assertApproxEqAbs(afterB.claim, before.claim, before.claim / 1e9 + 1e12, "claim");
        if (due) assertEq(risk.markPrice(), oracle.price(), "mark not at the oracle");
        assertApproxEqAbs(afterB.lpEquity, before.lpEquity, 1e12, "LP equity");
        assertBook();
    }
}

/// @notice The same mechanism on a 5x book: a 99% long wipe needs a ~60% drop in the underlying.
contract Restrike5xTest is FPoolsHarness {
    function setUp() public {
        _deployLab();
    }

    function test_5xCrashRestrikes() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        _setOracle(40e8); // -80%
        assertEq(synth.epoch(), 1);
        assertEq(risk.markPrice(), 40e18);
        _buy(attacker, 40 * QUOTE_UNIT);
        assertEq(synth.balanceOf(attacker), 1e18);
        assertBook();
    }
}

contract FPoolsTokenEpochTest is FPoolsHarness {
    FPoolsToken internal t;
    address internal a = address(0xAA);
    address internal b = address(0xBB);

    function setUp() public {
        t = new FPoolsToken("T", "T");
        t.setMinter(address(this));
    }

    function _ln(uint256 wad) internal pure returns (int256) {
        return WadMath.lnWad(int256(wad));
    }

    function test_lazyScalingAndSupplyBound() public {
        t.mint(a, 100e18);
        t.mint(b, 33e18 + 7);
        t.restrike(_ln(0.5e18));
        assertApproxEqAbs(t.balanceOf(a), 50e18, 1e3);
        assertApproxEqAbs(t.balanceOf(b), uint256(33e18 + 7) / 2, 1e3);
        assertGe(t.totalSupply(), t.balanceOf(a) + t.balanceOf(b));

        vm.prank(a);
        t.transfer(b, 10e18);
        t.restrike(_ln(4e18)); // forward split
        assertApproxEqAbs(t.balanceOf(a), 160e18, 1e4);
        assertGe(t.totalSupply(), t.balanceOf(a) + t.balanceOf(b));

        t.burn(a, t.balanceOf(a));
        assertEq(t.balanceOf(a), 0);
    }

    /// @dev A holder untouched across many splits converts in one step (no per-epoch loop).
    function test_dormantHolderAcrossManySplits() public {
        t.mint(a, 7e18);
        for (uint256 i; i < 300; ++i) {
            t.restrike(i % 2 == 0 ? _ln(50e18) : _ln(0.02e18));
        }
        uint256 g = gasleft();
        uint256 bal = t.balanceOf(a);
        assertLt(g - gasleft(), 20_000, "balanceOf should be O(1)");
        assertApproxEqRel(bal, 7e18, 1e6);
        assertGe(t.totalSupply(), bal);
    }

    function test_scaleMustBeNonzero() public {
        vm.expectRevert(FPoolsToken.InvalidScale.selector);
        t.restrike(0);
    }

    function test_deepWipeRoundsToZero() public {
        t.mint(a, 5e18);
        t.restrike(-50e18);
        assertEq(t.balanceOf(a), 0);
        t.mint(a, 1e18);
        assertEq(t.balanceOf(a), 1e18);
    }
}
