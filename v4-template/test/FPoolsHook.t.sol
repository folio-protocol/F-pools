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

contract FPoolsHookTest is BaseTest {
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

    address internal trader = address(0xB0B);
    address internal lp = address(0xA11);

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

        // Compute hook address flags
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

        // Wire ownership: hook is minter and risk owner
        synth.setMinter(address(hook));
        risk.initialize(oracle.price(), oracle.price());
        risk.transferOwnership(address(hook));

        // Sort currencies for pool key
        Currency c0 = Currency.unwrap(synthCurrency) < Currency.unwrap(quoteCurrency) ? synthCurrency : quoteCurrency;
        Currency c1 = Currency.unwrap(synthCurrency) < Currency.unwrap(quoteCurrency) ? quoteCurrency : synthCurrency;
        poolKey = PoolKey(c0, c1, 3000, 60, IHooks(hook));
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        // Seed PM with tokens so take() works during swaps.
        quoteToken.mint(address(poolManager), 1_000_000e18);
        deal(address(synth), address(poolManager), 1_000_000e18, true);

        // LP deposits backing to hook
        quoteToken.mint(lp, 1_000_000e18);
        vm.prank(lp);
        quoteToken.approve(address(hook), type(uint256).max);
        vm.prank(lp);
        hook.addBacking(10_000e18);

        // Trader setup
        quoteToken.mint(trader, 100_000e18);
        vm.prank(trader);
        quoteToken.approve(address(swapRouter), type(uint256).max);
        vm.prank(trader);
        synth.approve(address(swapRouter), type(uint256).max);
    }

    function test_hookPermissionFlagsMatchAddress() public view {
        IHooks h = IHooks(address(hook));
        Hooks.validateHookPermissions(h, hook.getHookPermissions());
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, hook.permissionFlags());
    }

    function test_oracleScalesToWad() public view {
        assertEq(oracle.price(), 200e18);
    }

    function test_lpBacking() public view {
        assertEq(hook.yPool(), 10_000e18, "hook quote");
        assertEq(hook.lpShares(lp), 10_000e18, "lp shares");
        assertEq(hook.totalShares(), 10_000e18, "total shares");
    }

    function test_buySynth_exactInput() public {
        bool buyZeroForOne = _buyDirection();

        uint256 quoteBefore = quoteToken.balanceOf(trader);
        uint256 synthBefore = synth.balanceOf(trader);

        vm.prank(trader);
        swapRouter.swapExactTokensForTokens({
            amountIn: 1_000e18,
            amountOutMin: 0,
            zeroForOne: buyZeroForOne,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: trader,
            deadline: block.timestamp + 1
        });

        // At P_target = $200, 1000 quote buys 5 synth
        assertEq(quoteToken.balanceOf(trader), quoteBefore - 1_000e18, "trader quote spent");
        assertEq(synth.balanceOf(trader), synthBefore + 5e18, "trader synth received");
        // Hook quote = 10k LP + 1k trader
        assertEq(hook.yPool(), 11_000e18, "hook quote after buy");
        // Trader claim
        assertEq(risk.traderClaim(hook.xTrader()), 1_000e18, "trader claim");
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), 10_000e18, "lp equity");
    }

    function test_buyRevertsWhenMarketDormant() public {
        // Oracle falls 97.5%: the mark drops below the buy floor.
        feed.set(5e8);
        assertLt(risk.markAt(oracle.price()), risk.minPrice());

        vm.expectRevert();
        vm.prank(trader);
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: _buyDirection(),
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: trader,
            deadline: block.timestamp + 1
        });
    }

    function test_sellSynth_exactInput() public {
        // First buy 5 synth
        _traderBuy(1_000e18);
        assertEq(synth.balanceOf(trader), 5e18);

        // Sell all 5 synth
        uint256 quoteBefore = quoteToken.balanceOf(trader);

        vm.prank(trader);
        swapRouter.swapExactTokensForTokens({
            amountIn: 5e18,
            amountOutMin: 0,
            zeroForOne: _sellDirection(),
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: trader,
            deadline: block.timestamp + 1
        });

        // At P_target = $200, 5 synth sells for 1,000 quote
        assertEq(synth.balanceOf(trader), 0, "trader synth after sell");
        assertEq(quoteToken.balanceOf(trader) - quoteBefore, 1_000e18, "trader quote received");
        assertEq(hook.xTrader(), 0, "xTrader after full sell");
        assertEq(hook.yPool(), 10_000e18, "hook quote back to LP only");
    }

    function test_spec_underlyingUp10_thenSell() public {
        _traderBuy(1_000e18);

        uint256 pWant = risk.markAt(220e18);
        feed.set(220e8);
        hook.sync();

        assertEq(risk.lastTargetPrice(), pWant, "P_target follows curve");
        uint256 claim = risk.traderClaim(hook.xTrader());
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), hook.yPool() - claim);

        uint256 quoteBefore = quoteToken.balanceOf(trader);

        vm.prank(trader);
        swapRouter.swapExactTokensForTokens({
            amountIn: 5e18,
            amountOutMin: 0,
            zeroForOne: _sellDirection(),
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: trader,
            deadline: block.timestamp + 1
        });

        assertEq(quoteToken.balanceOf(trader) - quoteBefore, claim, "sell proceeds = claim");
        assertEq(hook.xTrader(), 0, "no trader tokens");
        assertEq(hook.yPool(), 11_000e18 - claim, "LP equity is hook quote");
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), hook.yPool(), "LP equity after");
    }

    function test_spec_underlyingDown10() public {
        _traderBuy(1_000e18);
        uint256 pWant = risk.markAt(180e18);
        feed.set(180e8);
        hook.sync();

        assertEq(risk.lastTargetPrice(), pWant, "P_target down");
        uint256 claim = risk.traderClaim(hook.xTrader());
        assertLt(claim, 1_000e18);
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), hook.yPool() - claim);
    }

    function test_accountingInvariant_traderPnlPlusLpPnl_zero() public {
        _traderBuy(1_000e18);

        feed.set(220e8);
        hook.sync();

        uint256 claim = risk.traderClaim(hook.xTrader());
        uint256 yAfterBuy = hook.yPool();

        vm.prank(trader);
        swapRouter.swapExactTokensForTokens({
            amountIn: 5e18,
            amountOutMin: 0,
            zeroForOne: _sellDirection(),
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: trader,
            deadline: block.timestamp + 1
        });

        assertEq(hook.yPool(), yAfterBuy - claim, "LP backing");
        assertEq(quoteToken.balanceOf(trader), 99_000e18 + claim, "trader total quote");
    }

    function test_secondInitializeDifferentFeeReverts() public {
        PoolKey memory other = PoolKey({
            currency0: poolKey.currency0,
            currency1: poolKey.currency1,
            fee: 500,
            tickSpacing: 60,
            hooks: IHooks(hook)
        });
        vm.expectRevert();
        poolManager.initialize(other, Constants.SQRT_PRICE_1_1);
        assertEq(PoolId.unwrap(hook.poolId()), PoolId.unwrap(poolKey.toId()), "canonical poolId kept");
    }

    function test_wrongCurrencyInitializeRevertsOnFreshHook() public {
        address flags = address(
            uint160(uint256(hook.permissionFlags()) ^ (0x6666 << 144))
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
        FPoolsHook fresh = FPoolsHook(flags);

        MockERC20 fake = new MockERC20("FAKE", "FAKE", 18);
        Currency c0 = address(synth) < address(fake) ? synthCurrency : Currency.wrap(address(fake));
        Currency c1 = address(synth) < address(fake) ? Currency.wrap(address(fake)) : synthCurrency;
        vm.expectRevert();
        poolManager.initialize(PoolKey(c0, c1, 3000, 60, IHooks(fresh)), Constants.SQRT_PRICE_1_1);
        assertFalse(fresh.poolConfigured());

        poolManager.initialize(
            PoolKey(poolKey.currency0, poolKey.currency1, 3000, 60, IHooks(fresh)),
            Constants.SQRT_PRICE_1_1
        );
        assertTrue(fresh.poolConfigured());
    }

    // ─── preview / lens tests ─────────────────────────────────────

    function test_previewBuy() public view {
        // At P=$200, $1000 should buy 5 synth
        uint256 out = lens.previewBuy(hook, 1_000e18);
        assertEq(out, 5e18, "previewBuy: 1000 quote -> 5 synth");
    }

    function test_previewSell() public view {
        // At P=$200, 5 synth should sell for $1000
        uint256 out = lens.previewSell(hook, 5e18);
        assertEq(out, 1_000e18, "previewSell: 5 synth -> 1000 quote");
    }

    function test_poolHealth_noTraders() public view {
        (uint256 price, uint256 lev, uint256 lpEq, uint256 claim, bool paused) = lens.poolHealth(hook);
        assertEq(price, 200e18, "price");
        assertEq(lev, 5e18, "leverage");
        assertEq(lpEq, 10_000e18, "LP equity = full backing");
        assertEq(claim, 0, "no trader claim");
        assertFalse(paused);
    }

    function test_poolHealth_afterTrade() public {
        _traderBuy(1_000e18);

        (uint256 price, uint256 lev, uint256 lpEq, uint256 claim, bool dormant) = lens.poolHealth(hook);
        assertEq(price, 200e18, "mark");
        assertEq(claim, 1_000e18, "claim = $1k");
        assertEq(lpEq, 10_000e18, "LP equity unchanged");
        // L = 5 * 10k / 11k
        assertApproxEqRel(lev, uint256(5e18) * 10 / 11, 1e12, "leverage from the book");
        assertFalse(dormant);
    }

    function test_previewBuyImpact() public view {
        // No existing traders. Buy $5,000 into $10k LP pool: T = 5k, Y = 15k, s = 33.33%.
        (uint256 synthOut, uint256 shareAfter, uint256 feePaid) = lens.previewBuyImpact(hook, 5_000e18);
        assertEq(synthOut, 25e18, "25 synth for $5k");
        assertEq(shareAfter, 3333, "long share after the buy");
        assertEq(feePaid, 0, "zero-fee lab");
    }

    function test_snapshot_matchesPrimitives() public {
        _traderBuy(1_000e18);
        FPoolsLens.Snapshot memory s = lens.snapshot(hook);
        assertEq(s.hook, address(hook));
        assertEq(s.backingWad, hook.yPool());
        assertEq(s.xTrader, hook.xTrader());
        assertEq(s.claimWad + s.lpEquityWad, s.backingWad, "claim + LP equity = Y");
        assertEq(s.longShareBps, 909, "1k / 11k");
        assertEq(s.sharePriceWad, 1e18, "no PnL yet: share price par");
        assertTrue(s.oracleLive);

        FPoolsLens.Account memory a = lens.account(hook, lp);
        assertEq(a.shares, 10_000e18);
        assertEq(a.lpValueWad, 10_000e18);
    }

    function test_previewAddBacking() public view {
        // Pool has $10k LP, 10k shares. Adding $5k should give 5k shares.
        (uint256 sharesOut, uint256 shareBps) = lens.previewAddBacking(hook, 5_000e18);
        assertEq(sharesOut, 5_000e18, "5k shares for $5k");
        // 5k / 15k total = 3333 bps = 33.33%
        assertEq(shareBps, 3333, "33.33% of pool");
    }

    function test_previewRemoveBacking() public view {
        uint256 quoteOut = lens.previewRemoveBacking(hook, 10_000e18);
        assertEq(quoteOut, 10_000e18, "full withdrawal = $10k");
    }

    // ─── helpers ────────────────────────────────────────────────────

    function _traderBuy(uint256 quoteIn) internal {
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

    function _buyDirection() internal view returns (bool) {
        bool synthIs0 = Currency.unwrap(poolKey.currency0) == address(synth);
        return !synthIs0;
    }

    function _sellDirection() internal view returns (bool) {
        return !_buyDirection();
    }
}
