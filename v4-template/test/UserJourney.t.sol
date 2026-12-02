// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {BaseTest} from "./utils/BaseTest.sol";
import {MockNvdaFeed} from "./mocks/MockNvdaFeed.sol";

import {FPoolsToken} from "../src/FPoolsToken.sol";
import {OracleAdapter, IAggregatorV3} from "../src/OracleAdapter.sol";
import {RiskManager} from "../src/RiskManager.sol";
import {FPoolsHook} from "../src/FPoolsHook.sol";
import {FPoolsProtocol} from "../src/FPoolsProtocol.sol";
import {FPoolsLens} from "../src/FPoolsLens.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

/// @notice End-to-end user journey stories.
/// Each test is a multi-step narrative validating the system from setup through resolution.
contract UserJourneyTest is BaseTest {
    using PoolIdLibrary for PoolKey;

    FPoolsToken internal synth;
    OracleAdapter internal oracle;
    RiskManager internal risk;
    FPoolsHook internal hook;
    FPoolsProtocol internal protocol;
    FPoolsLens internal lens;
    MockNvdaFeed internal feed;
    MockERC20 internal quoteToken;

    Currency internal quoteCurrency;
    Currency internal synthCurrency;
    PoolKey internal poolKey;

    address internal alice = address(0xA11CE);
    address internal bob   = address(0xB0B);
    address internal carol = address(0xCA201);
    address internal lp1   = address(0x1D1);
    address internal lp2   = address(0x1D2);

    function setUp() public {
        deployArtifactsAndLabel();
        protocol = new FPoolsProtocol(address(this), address(this));
        lens = new FPoolsLens();

        synth = new FPoolsToken("TestSynth", "TSx5");
        feed = new MockNvdaFeed();
        oracle = new OracleAdapter(IAggregatorV3(address(feed)), 1 days, address(0), IAggregatorV3(address(0)), 0);
        risk = new RiskManager(5e18, oracle, 0);
        quoteToken = deployToken();
        quoteCurrency = Currency.wrap(address(quoteToken));
        synthCurrency = Currency.wrap(address(synth));

        address flags = address(
            uint160(
                uint256(
                    Hooks.BEFORE_INITIALIZE_FLAG
                        | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
                        | Hooks.BEFORE_SWAP_FLAG
                        | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
                )
            ) ^ (0x5555 << 144)
        );

        FPoolsHook.FeeConfig memory feeCfg = FPoolsHook.FeeConfig({
            swapFeeBps: 0,
            protocolFeeBps: 0,
            mintFeeBps: 0,
            redeemFeeBps: 0,
            bandLowBps: 0, bandHighBps: 0, maxSurchargeBps: 0,
            owner: address(this),
            protocol: address(protocol),
            poolFee: 3000,
            tickSpacing: 60,
            ageFeeMilliBps: 0,
            maxAgeSurchargeBps: 0
        });
        bytes memory constructorArgs = abi.encode(poolManager, synth, oracle, risk, quoteToken, feeCfg);
        deployCodeTo("FPoolsHook.sol:FPoolsHook", constructorArgs, flags);
        hook = FPoolsHook(flags);

        synth.setMinter(address(hook));
        risk.initialize(oracle.price(), oracle.price());
        risk.transferOwnership(address(hook));

        Currency c0 = Currency.unwrap(synthCurrency) < Currency.unwrap(quoteCurrency) ? synthCurrency : quoteCurrency;
        Currency c1 = Currency.unwrap(synthCurrency) < Currency.unwrap(quoteCurrency) ? quoteCurrency : synthCurrency;
        poolKey = PoolKey(c0, c1, 3000, 60, IHooks(hook));
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        quoteToken.mint(address(poolManager), 1_000_000e18);
        deal(address(synth), address(poolManager), 1_000_000e18, true);
    }

    // ─── helpers ────────────────────────────────────────────────────

    function _fundTrader(address trader, uint256 quoteAmt) internal {
        quoteToken.mint(trader, quoteAmt);
        vm.startPrank(trader);
        quoteToken.approve(address(swapRouter), type(uint256).max);
        synth.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _fundLp(address lp, uint256 quoteAmt) internal {
        quoteToken.mint(lp, quoteAmt);
        vm.startPrank(lp);
        quoteToken.approve(address(hook), type(uint256).max);
        vm.stopPrank();
    }

    function _buy(address trader, uint256 quoteIn) internal {
        vm.prank(trader);
        swapRouter.swapExactTokensForTokens({
            amountIn: quoteIn,
            amountOutMin: 0,
            zeroForOne: _buyDirection(),
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: trader,
            deadline: block.timestamp + 1
        });
    }

    function _sell(address trader, uint256 synthIn) internal {
        vm.prank(trader);
        swapRouter.swapExactTokensForTokens({
            amountIn: synthIn,
            amountOutMin: 0,
            zeroForOne: _sellDirection(),
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: trader,
            deadline: block.timestamp + 1
        });
    }

    function _buyDirection() internal view returns (bool) {
        bool synthIs0 = Currency.unwrap(poolKey.currency0) == address(synth);
        return !synthIs0;
    }

    function _sellDirection() internal view returns (bool) {
        return !_buyDirection();
    }

    function _feedToWad(int256 answer) internal pure returns (uint256) {
        return uint256(answer) * 1e10;
    }

    /// @dev Set the mock feed, sync, and return the curve mark.
    function _sync(int256 answer) internal returns (uint256 pTarget) {
        pTarget = risk.markAt(_feedToWad(answer));
        feed.set(answer);
        hook.sync();
        assertEq(risk.lastTargetPrice(), pTarget);
    }

    // ═══════════════════════════════════════════════════════════════
    //  Story 1: Two traders, different entries, underlying moves, both exit
    // ═══════════════════════════════════════════════════════════════

    function test_story_twoTradersDifferentEntries() public {
        _fundLp(lp1, 50_000e18);
        vm.prank(lp1);
        hook.addBacking(50_000e18);

        _fundTrader(alice, 100_000e18);
        _fundTrader(bob, 100_000e18);

        _buy(alice, 2_000e18);
        assertEq(synth.balanceOf(alice), 10e18, "alice: 10 synth");
        assertEq(hook.yPool(), 52_000e18, "yPool after alice buy");

        uint256 p1 = _sync(220e8);
        assertGt(p1, 200e18, "mark rises with the oracle");
        assertLt(p1, FullMath.mulDiv(200e18, 1.61051e18, 1e18), "below the no-longs ceiling 200 * 1.1^5");

        uint256 bobSynth = lens.previewBuy(hook, 3_000e18);
        _buy(bob, 3_000e18);
        assertEq(synth.balanceOf(bob), bobSynth, "bob fills at curve mark");
        assertEq(hook.yPool(), 55_000e18, "yPool after bob buy");

        uint256 x = hook.xTrader();
        assertEq(x, 10e18 + bobSynth, "xTrader");
        assertEq(risk.traderClaim(x), FullMath.mulDiv(x, p1, 1e18), "claim at p1");

        uint256 p2 = _sync(242e8);
        assertGt(p2, p1, "mark keeps rising");
        assertLt(p2, FullMath.mulDiv(200e18, 2.5937424601e18, 1e18), "below the no-longs ceiling 200 * 1.21^5");
        uint256 claim2 = risk.traderClaim(hook.xTrader());

        uint256 aliceQuoteBefore = quoteToken.balanceOf(alice);
        uint256 alicePartial = lens.previewSell(hook, 4e18);
        _sell(alice, 4e18);
        assertEq(quoteToken.balanceOf(alice) - aliceQuoteBefore, alicePartial, "alice sells 4 at p2");
        assertEq(synth.balanceOf(alice), 6e18, "alice: 6 remaining");

        uint256 bobQuoteBefore = quoteToken.balanceOf(bob);
        uint256 bobOut = lens.previewSell(hook, bobSynth);
        _sell(bob, bobSynth);
        assertEq(quoteToken.balanceOf(bob) - bobQuoteBefore, bobOut, "bob full exit at p2");
        assertEq(synth.balanceOf(bob), 0, "bob: fully exited");

        aliceQuoteBefore = quoteToken.balanceOf(alice);
        uint256 aliceRest = lens.previewSell(hook, 6e18);
        _sell(alice, 6e18);
        assertEq(quoteToken.balanceOf(alice) - aliceQuoteBefore, aliceRest, "alice exits rest at p2");

        assertEq(hook.xTrader(), 0, "all exited");
        assertEq(hook.yPool(), 55_000e18 - claim2, "Y after all claims paid");
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), hook.yPool(), "LP equity = yPool (no claims)");

        uint256 alicePnl = quoteToken.balanceOf(alice) - 100_000e18;
        uint256 bobPnl = quoteToken.balanceOf(bob) - 100_000e18;
        uint256 lpLoss = 50_000e18 - hook.yPool();
        assertEq(alicePnl + bobPnl, lpLoss, "trader PnL + LP PnL = 0");
    }

    // ═══════════════════════════════════════════════════════════════
    //  Story 2: LP lifecycle — add, trader profits, LP withdraws at loss
    // ═══════════════════════════════════════════════════════════════

    function test_story_lpAddRemoveAfterTraderProfit() public {
        _fundLp(lp1, 20_000e18);
        _fundLp(lp2, 30_000e18);
        vm.prank(lp1);
        hook.addBacking(20_000e18);
        vm.prank(lp2);
        hook.addBacking(30_000e18);

        assertEq(hook.totalShares(), 50_000e18, "total shares");
        assertEq(hook.lpShares(lp1), 20_000e18, "lp1 shares");
        assertEq(hook.lpShares(lp2), 30_000e18, "lp2 shares");

        _fundTrader(alice, 100_000e18);
        _buy(alice, 5_000e18);
        assertEq(hook.yPool(), 55_000e18, "yPool after buy");

        _sync(220e8);

        assertEq(hook.xTrader(), 25e18, "25 synth");
        uint256 claim = risk.traderClaim(hook.xTrader());
        assertGt(claim, 5_000e18, "longs gained");
        assertLt(claim, FullMath.mulDiv(5_000e18, 1.61051e18, 1e18), "below the no-longs ceiling");

        uint256 lpEq = risk.lpEquity(hook.yPool(), hook.xTrader());
        assertEq(lpEq, 55_000e18 - claim, "LP equity = Y - claim");

        uint256 lp1Before = quoteToken.balanceOf(lp1);
        vm.prank(lp1);
        hook.removeBacking(20_000e18);
        uint256 lp1Received = quoteToken.balanceOf(lp1) - lp1Before;
        assertEq(lp1Received, FullMath.mulDiv(lpEq, 20_000e18, 50_000e18), "LP1 pro-rata of post-mark equity");

        assertEq(hook.yPool(), 55_000e18 - lp1Received, "yPool after LP1 exit");
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), lpEq - lp1Received, "remaining LP equity");
        assertLt(risk.traderClaim(hook.xTrader()), hook.yPool(), "system still solvent");

        assertEq(hook.lpShares(lp2), 30_000e18, "lp2 shares unchanged");
        assertEq(hook.totalShares(), 30_000e18, "total shares after lp1 exit");
    }

    // ═══════════════════════════════════════════════════════════════
    //  Story 3: Thin book rally: the claim caps below backing, nobody is stuck
    // ═══════════════════════════════════════════════════════════════

    function test_story_rallyCapsAtBackingAndEveryoneCanExit() public {
        _fundLp(lp1, 10_000e18);
        vm.prank(lp1);
        hook.addBacking(10_000e18);

        _fundTrader(alice, 100_000e18);
        _buy(alice, 5_000e18);
        assertEq(hook.xTrader(), 25e18);
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), 10_000e18);

        // Underlying +100%. The old linear step paid longs 15,000 out of a 15,000 book and
        // paused the market. Updating leverage along the move caps the claim below backing.
        _sync(400e8);

        uint256 y = hook.yPool();
        uint256 claim = risk.traderClaim(hook.xTrader());
        assertLt(claim, y, "claim below backing");
        assertGt(risk.lpEquity(y, hook.xTrader()), 0, "LP equity survives");
        // T/(Y-T) = (5000/10000) * 2^5 = 16
        assertApproxEqRel(claim, FullMath.mulDiv(15_000e18, 16e18, 17e18), 1e9);
        assertLt(risk.currentLeverage(y, hook.xTrader()), 1e18, "winners lose leverage");

        // Buys stay open.
        _fundTrader(bob, 100_000e18);
        uint256 bobSynth = lens.previewBuy(hook, 600e18);
        _buy(bob, 600e18);
        assertEq(synth.balanceOf(bob), bobSynth, "bob fills at the mark");

        // Sells fill at the mark.
        uint256 aliceBefore = quoteToken.balanceOf(alice);
        uint256 expected = lens.previewSell(hook, 15e18);
        _sell(alice, 15e18);
        assertEq(quoteToken.balanceOf(alice) - aliceBefore, expected, "alice sells 15 at the mark");
        assertEq(hook.xTrader(), 10e18 + bobSynth, "tokens left");

        // LP withdrawal is not blocked.
        uint256 lpBefore = quoteToken.balanceOf(lp1);
        uint256 half = hook.lpShares(lp1) / 2;
        vm.prank(lp1);
        hook.removeBacking(half);
        assertGt(quoteToken.balanceOf(lp1), lpBefore, "lp1 withdrew");
    }

    // ═══════════════════════════════════════════════════════════════
    //  Story 4: Underlying drops, trader loses, LP profits, full cycle
    // ═══════════════════════════════════════════════════════════════

    function test_story_underlyingDropTraderLoss() public {
        _fundLp(lp1, 50_000e18);
        vm.prank(lp1);
        hook.addBacking(50_000e18);

        _fundTrader(alice, 10_000e18);
        _buy(alice, 2_000e18);

        uint256 pDown = _sync(180e8);
        assertLt(pDown, 200e18);
        assertGt(pDown, 100e18, "curve loss is smaller than old 5x drop to $100");

        uint256 claimDown = risk.traderClaim(hook.xTrader());
        assertLt(claimDown, 2_000e18);
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), 52_000e18 - claimDown);

        uint256 aliceBefore = quoteToken.balanceOf(alice);
        _sell(alice, 10e18);
        uint256 aliceReceived = quoteToken.balanceOf(alice) - aliceBefore;
        assertEq(aliceReceived, claimDown, "alice exits at marked claim");

        assertEq(hook.yPool(), 52_000e18 - claimDown, "LP keeps the trader loss");

        uint256 lp1Before = quoteToken.balanceOf(lp1);
        uint256 lp1Shares = hook.lpShares(lp1);
        vm.prank(lp1);
        hook.removeBacking(lp1Shares);
        uint256 lp1Received = quoteToken.balanceOf(lp1) - lp1Before;
        assertEq(lp1Received, 52_000e18 - claimDown, "LP1 withdraws remaining Y");

        assertEq(lp1Received - 50_000e18, 10_000e18 - quoteToken.balanceOf(alice), "PnL zero-sum");
    }

    // ═══════════════════════════════════════════════════════════════
    //  Story 5: Synth transfer between traders — exposure moves
    // ═══════════════════════════════════════════════════════════════

    function test_story_tokenTransferBetweenTraders() public {
        _fundLp(lp1, 50_000e18);
        vm.prank(lp1);
        hook.addBacking(50_000e18);

        _fundTrader(alice, 100_000e18);
        _fundTrader(carol, 100_000e18);

        _buy(alice, 2_000e18);
        assertEq(hook.xTrader(), 10e18, "xTrader: 10");

        // Alice sends 4 tokens to Carol
        vm.prank(alice);
        synth.transfer(carol, 4e18);

        assertEq(hook.xTrader(), 10e18, "xTrader still 10 after transfer");
        assertEq(synth.balanceOf(alice), 6e18, "alice: 6");
        assertEq(synth.balanceOf(carol), 4e18, "carol: 4");
        assertEq(risk.traderClaim(hook.xTrader()), 2_000e18, "total claim unchanged");

        uint256 pMove = _sync(220e8);
        assertEq(risk.traderClaim(hook.xTrader()), FullMath.mulDiv(10e18, pMove, 1e18));

        _sell(alice, 6e18);
        _sell(carol, 4e18);
        assertEq(hook.xTrader(), 0, "all exited");
    }

    // ═══════════════════════════════════════════════════════════════
    //  Story 6: Compound over 3 oracle moves
    // ═══════════════════════════════════════════════════════════════

    function test_story_compoundingOverThreeMoves() public {
        _fundLp(lp1, 100_000e18);
        vm.prank(lp1);
        hook.addBacking(100_000e18);

        _fundTrader(alice, 100_000e18);
        _buy(alice, 1_000e18);

        uint256 L0 = risk.currentLeverage(hook.yPool(), hook.xTrader());
        uint256 p1 = _sync(220e8);
        assertGt(p1, 200e18, "move 1 up");
        assertLt(p1, FullMath.mulDiv(200e18, 1.61051e18, 1e18), "move 1 below the no-longs ceiling");
        uint256 L1 = risk.currentLeverage(hook.yPool(), hook.xTrader());
        assertLt(L1, L0, "leverage falls as trader equity grows");

        uint256 p2 = _sync(242e8);
        assertGt(p2, p1, "move 2 up");
        assertLt(p2, FullMath.mulDiv(200e18, 2.5937424601e18, 1e18), "move 2 below the no-longs ceiling");

        uint256 p3 = _sync(218e8);
        assertTrue(p3 != 200e18, "not rebased to underlying dollar price");
        assertTrue(p3 != p1, "compounds from last synth mark");
    }
}
