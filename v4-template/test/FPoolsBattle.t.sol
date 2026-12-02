// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {FPoolsHarness} from "./utils/FPoolsHarness.sol";
import {FPoolsHook} from "../src/FPoolsHook.sol";
import {OracleAdapter} from "../src/OracleAdapter.sol";

/// @notice Tries to mint a v4 CLAMM position against the FPools pool. Must revert.
contract DirectLiqAttack is IUnlockCallback {
    IPoolManager public immutable pm;

    constructor(IPoolManager pm_) {
        pm = pm_;
    }

    function attack(PoolKey calldata key) external {
        pm.unlock(abi.encode(key));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        PoolKey memory key = abi.decode(data, (PoolKey));
        pm.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(0)}),
            ""
        );
        return "";
    }
}

/// @notice Local battle tests on the same bytecode shape as production (6-decimal quote, mock feed).
/// Run: forge test --match-contract FPoolsBattle -vvv
contract FPoolsBattleTest is FPoolsHarness {
    function setUp() public {
        _deployLab();
        assertBook();
    }

    function test_identity_afterBuySellAddRemove() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        assertBook();

        vm.prank(lp2);
        hook.addBacking(5_000 * QUOTE_UNIT);
        assertBook();

        _sell(trader, synth.balanceOf(trader) / 2);
        assertBook();

        uint256 shares = hook.lpShares(lp2);
        vm.prank(lp2);
        hook.removeBacking(shares);
        assertBook();
    }

    function test_fillMatchesMark_buyAndSell() public {
        uint256 p = risk.lastTargetPrice();
        uint256 quoteIn = 1_000 * QUOTE_UNIT;
        uint256 expectedSynth = FullMath.mulDiv(quoteIn * hook.quoteScale(), WAD, p);

        uint256 synthBefore = synth.balanceOf(trader);
        _buy(trader, quoteIn);
        assertEq(synth.balanceOf(trader) - synthBefore, expectedSynth, "buy fill != mark");

        uint256 quoteBefore = quoteToken.balanceOf(trader);
        _sell(trader, expectedSynth);
        uint256 expectedQuote = FullMath.mulDiv(expectedSynth, p, WAD) / hook.quoteScale();
        assertEq(quoteToken.balanceOf(trader) - quoteBefore, expectedQuote, "sell fill != mark");
        assertBook();
    }

    function test_heartbeat_sameFeedDoesNotRecompound() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        _setOracle(220e8);
        uint256 p = risk.lastTargetPrice();
        uint256 lastOracle = risk.lastOraclePrice();

        hook.sync();
        hook.sync();
        assertEq(risk.lastTargetPrice(), p, "recompounded on heartbeat");
        assertEq(risk.lastOraclePrice(), lastOracle);
        assertBook();
    }

    function test_pathIndependence_downThenUpRestoresStart() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        uint256 start = risk.lastTargetPrice();
        _setOracle(180e8);
        assertLt(risk.lastTargetPrice(), start);
        _setOracle(200e8);
        assertApproxEqRel(risk.lastTargetPrice(), start, 1e9, "round trip must restore the mark");
        assertBook();
    }

    function test_unsyncedGap_equalsSyncedPath() public {
        // The oracle moves with nobody touching the book, then one swap lands.
        // Same endpoint as a book that was synced on every print: same mark.
        _buy(trader, 2_000 * QUOTE_UNIT);
        uint256 jump;
        feed.set(128e8); // -36%, not synced
        jump = risk.markAt(oracle.price());
        assertGt(jump, 0);

        feed.set(200e8);
        hook.sync();
        for (uint256 i; i < 36; ++i) {
            feed.set(int256(200e8 - (i + 1) * 2e8));
            hook.sync();
        }
        assertApproxEqRel(risk.lastTargetPrice(), jump, 1e9, "gap != path");
        assertBook();
    }

    function _thinBook() internal {
        uint256 shares = hook.lpShares(lp);
        vm.prank(lp);
        hook.removeBacking(shares / 2);
        _buy(trader, 5_000 * QUOTE_UNIT);
        assertEq(hook.xTrader(), 25e18);
    }

    function test_rally_claimStaysBelowBacking_buysLpExitAndSellsStayOpen() public {
        _thinBook();

        _setOracle(400e8); // +100% on a thin book: the old linear step paid out more than Y
        (uint256 price, uint256 lev, uint256 lpEq, uint256 claim, bool paused) = lens.poolHealth(hook);
        assertFalse(paused, "a rally does not pause the market");
        assertLt(claim, hook.yPool(), "claim must stay below backing");
        assertGt(lpEq, 0, "LP equity never reaches zero");
        assertLt(lev, 1e18, "winning longs have lost most of their leverage");
        // T/(Y-T) = (5000/10000) * 2^5 = 16 -> T = 15000 * 16/17
        assertApproxEqRel(claim, FullMath.mulDiv(15_000e18, 16e18, 17e18), 1e9);
        assertEq(price, risk.lastTargetPrice());
        assertBook();

        // Buys still work.
        _buy(attacker, 100 * QUOTE_UNIT);
        assertBook();

        // LPs can leave with their remaining equity.
        uint256 lpShares_ = hook.lpShares(lp);
        vm.prank(lp);
        hook.removeBacking(lpShares_ / 2);
        assertBook();

        // Trader can sell everything at the mark.
        _sell(trader, synth.balanceOf(trader));
        assertBook();
    }

    function test_crash_goesDormant_lpExitAndSellsOpen_wakesOnRecovery() public {
        _thinBook();
        uint256 start = risk.lastTargetPrice();

        _setOracle(10e8); // -95%
        assertLt(risk.lastTargetPrice(), risk.minPrice(), "below the buy floor");
        (,,,, bool paused) = lens.poolHealth(hook);
        assertTrue(paused, "dormant");
        assertGt(risk.lastTargetPrice(), 0, "mark is a real price, not 1 wei");

        // New longs are refused...
        vm.expectRevert();
        _buy(attacker, QUOTE_UNIT);

        // ...LP withdrawal is not.
        uint256 shares = hook.lpShares(lp);
        vm.prank(lp);
        hook.removeBacking(shares / 2);
        assertBook();

        // The oracle recovers. LPs left while longs stayed, so the same book is thinner and
        // wakes below the old mark; with no LP exit it wakes exactly at the old mark (next test).
        _setOracle(200e8);
        uint256 woke = risk.lastTargetPrice();
        assertGe(woke, risk.minPrice(), "market awake");
        assertLt(woke, start, "thinner LP side recovers less");
        _buy(attacker, 100 * QUOTE_UNIT);
        assertBook();
    }

    function test_crash_noBookChange_recoversToStartMark() public {
        _thinBook();
        uint256 start = risk.lastTargetPrice();
        _setOracle(10e8);
        assertLt(risk.lastTargetPrice(), risk.minPrice());
        _setOracle(200e8);
        assertApproxEqRel(risk.lastTargetPrice(), start, 1e9, "recovered mark");
        _buy(attacker, 100 * QUOTE_UNIT);
        assertBook();
    }

    function test_incident_unsyncedCrashBuyFillsAtClosedFormMarkNotOneWei() public {
        // 15% longs at the pre-crash mark, then the oracle falls 36% with nobody syncing.
        _buy(trader, 3_500 * QUOTE_UNIT);
        uint256 xBefore = hook.xTrader();
        feed.set(128e8);
        uint256 mark = risk.markAt(oracle.price());
        assertGt(mark, risk.minPrice());

        uint256 synthBefore = synth.balanceOf(attacker);
        _buy(attacker, 2 * QUOTE_UNIT);
        uint256 minted = synth.balanceOf(attacker) - synthBefore;
        assertEq(minted, FullMath.mulDiv(2e18, WAD, mark), "fill at the closed-form mark");
        assertLt(minted, 1e18, "nothing like the 2e18 tokens the 1 wei fill minted");
        assertLt(hook.xTrader(), xBefore + 1e18);
        assertBook();
    }

    function test_zeroLpEquity_recapDoesNotCreditZombieShares() public {
        _thinBook();
        // Force the zero-equity state (claim >= backing) by anchoring more tokens than Y can cover.
        uint256 pOracle = oracle.price();
        uint256 yNow = hook.yPool();
        vm.prank(address(hook));
        risk.reanchor(pOracle, yNow, 100e18);
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), 0);
        uint256 zombie = hook.lpShares(lp);
        assertGt(zombie, 0);
        assertEq(hook.sharesOf(lp), zombie, "pre-recap live shares");

        vm.prank(lp2);
        uint256 minted = hook.addBacking(5_000 * QUOTE_UNIT);
        assertEq(minted, 5_000e18, "recapper is genesis 1:1");
        assertEq(hook.shareEpoch(), 1);
        assertEq(hook.totalShares(), 5_000e18);
        assertEq(hook.sharesOf(lp2), 5_000e18);
        assertEq(hook.sharesOf(lp), 0, "wiped LP must not keep a claim on new capital");

        vm.expectRevert(FPoolsHook.InsufficientShares.selector);
        vm.prank(lp);
        hook.removeBacking(1);
    }

    function test_twoLps_proRataShares() public {
        assertEq(hook.lpShares(lp), 20_000e18, "first LP not 1:1 wad");
        vm.prank(lp2);
        uint256 shares2 = hook.addBacking(10_000 * QUOTE_UNIT);
        assertEq(shares2, 10_000e18, "second LP not pro-rata at equal mark");
        assertEq(hook.totalShares(), 30_000e18);
        assertBook();
    }

    function test_addBacking_mintsAgainstPostMarkEquity() public {
        _buy(trader, 2_000 * QUOTE_UNIT);
        feed.set(180e8);
        uint256 pPost = risk.markAt(oracle.price());
        uint256 eqPost = hook.yPool() - FullMath.mulDiv(hook.xTrader(), pPost, WAD);
        uint256 supplyBefore = hook.totalShares();

        vm.prank(lp2);
        uint256 shares = hook.addBacking(10_000 * QUOTE_UNIT);

        uint256 expected = FullMath.mulDiv(10_000e18, supplyBefore, eqPost);
        assertEq(shares, expected, "shares minted on stale equity");
        assertBook();
    }

    function test_synthTransfer_doesNotChangeXTrader() public {
        _buy(trader, 2_000 * QUOTE_UNIT);
        uint256 x = hook.xTrader();
        vm.prank(trader);
        synth.transfer(attacker, 4e18);
        assertEq(hook.xTrader(), x);
        assertEq(risk.traderClaim(x), 2_000e18);
        assertBook();
    }

    function test_donateQuote_isExcess_notBacking_ownerSweeps() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        uint256 eqBefore = risk.lpEquity(hook.yPool(), hook.xTrader());
        uint256 markBefore = risk.lastTargetPrice();
        uint256 yBefore = hook.yPool();

        vm.prank(attacker);
        quoteToken.transfer(address(hook), 1_000 * QUOTE_UNIT);

        assertEq(hook.yPool(), yBefore, "donation must not become backing");
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), eqBefore, "LP equity unchanged");
        assertEq(risk.lastTargetPrice(), markBefore, "mark unchanged");
        assertBook();

        // Nothing for anyone but the owner.
        vm.prank(attacker);
        vm.expectRevert();
        hook.sweepExcess(attacker);

        uint256 got = hook.sweepExcess(address(0xFEE));
        assertEq(got, 1_000 * QUOTE_UNIT);
        assertEq(quoteToken.balanceOf(address(0xFEE)), 1_000 * QUOTE_UNIT);
        assertEq(hook.yPool(), yBefore, "backing untouched by the sweep");

        vm.expectRevert(FPoolsHook.NothingToCollect.selector);
        hook.sweepExcess(address(0xFEE));
        assertBook();
    }

    function test_donateQuote_cannotMoveTheMarkOrLeverage() public {
        _buy(trader, 1_000 * QUOTE_UNIT);
        uint256 leverageBefore = risk.currentLeverage(hook.yPool(), hook.xTrader());
        vm.prank(attacker);
        quoteToken.transfer(address(hook), 50_000 * QUOTE_UNIT);
        assertEq(risk.currentLeverage(hook.yPool(), hook.xTrader()), leverageBefore);
        _buy(trader, 100 * QUOTE_UNIT);
        assertBook();
    }

    function test_directModifyLiquidity_reverts() public {
        DirectLiqAttack atk = new DirectLiqAttack(poolManager);
        vm.expectRevert();
        atk.attack(poolKey);
    }

    function test_staleFeed_reverts() public {
        vm.warp(block.timestamp + MAX_STALENESS + 1);
        vm.expectRevert(OracleAdapter.StalePrice.selector);
        oracle.price();
    }

    function test_oraclePaused_reverts() public {
        pausable.setPaused(true);
        vm.expectRevert(OracleAdapter.OraclePaused.selector);
        oracle.price();
    }

    function testFuzz_syncKeepsClaimLeY(uint256 rawAnswer) public {
        _buy(trader, 2_000 * QUOTE_UNIT);
        int256 answer = int256(bound(rawAnswer, 5e8, 8_000e8));
        feed.set(answer);
        hook.sync();
        assertBook();
        assertEq(
            risk.currentLeverage(hook.yPool(), hook.xTrader()),
            risk.leverageFromEquities(
                risk.traderClaim(hook.xTrader()), risk.lpEquity(hook.yPool(), hook.xTrader())
            )
        );
    }

    function testFuzz_buySellRoundTrip(uint256 rawQuote) public {
        uint256 quoteIn = bound(rawQuote, QUOTE_UNIT, 5_000 * QUOTE_UNIT);
        uint256 quoteBefore = quoteToken.balanceOf(trader);
        uint256 yBefore = hook.yPool();
        _buy(trader, quoteIn);
        uint256 got = synth.balanceOf(trader);
        _sell(trader, got);
        assertEq(synth.balanceOf(trader), 0);
        assertLe(quoteBefore - quoteToken.balanceOf(trader), QUOTE_UNIT, "round-trip quote leak");
        assertLe(yBefore > hook.yPool() ? yBefore - hook.yPool() : 0, 1e18, "round-trip y leak");
        assertBook();
    }

    function test_hookDataMinOut_revertsWhenTooHigh() public {
        vm.prank(trader);
        vm.expectRevert();
        swapRouter.swapExactTokensForTokens({
            amountIn: QUOTE_UNIT,
            amountOutMin: 0,
            zeroForOne: _buyDirection(),
            poolKey: poolKey,
            hookData: abi.encode(type(uint256).max),
            receiver: trader,
            deadline: block.timestamp + 1
        });
    }
}
