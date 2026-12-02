// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {FPoolsHarness} from "./utils/FPoolsHarness.sol";
import {FPoolsProtocol} from "../src/FPoolsProtocol.sol";
import {FPoolsHook} from "../src/FPoolsHook.sol";
import {FPoolsHookFlags} from "../src/FPoolsHookFlags.sol";

/// @notice Fee-enabled suite. Same lab as the zero-fee battle tests, but with the
/// production fee schedule: 30 bps swap (50% to protocol), 10 bps mint/redeem.
///
/// New invariant with fees:
///   Trader_PnL + LP_PnL + Protocol_Revenue = 0
///
/// Numbers assume the harness start state: P_target = $200 (WAD), 6-decimal quote,
/// first LP = 20,000 USDG (mint fee waived for the first LP).
contract FPoolsFeesTest is FPoolsHarness {
    uint16 internal constant SWAP_FEE = 30;
    uint16 internal constant PROTOCOL_FEE = 5000;
    uint16 internal constant MINT_FEE = 10;
    uint16 internal constant REDEEM_FEE = 10;

    address internal treasury = address(0x7EA);

    function _feeConfig() internal view override returns (FPoolsHook.FeeConfig memory) {
        return FPoolsHook.FeeConfig({
            swapFeeBps: SWAP_FEE,
            protocolFeeBps: PROTOCOL_FEE,
            mintFeeBps: MINT_FEE,
            redeemFeeBps: REDEEM_FEE,
            bandLowBps: 0, bandHighBps: 0, maxSurchargeBps: 0,
            owner: address(this),
            protocol: address(protocolCfg),
            poolFee: 3000,
            tickSpacing: 60,
            ageFeeMilliBps: 0,
            maxAgeSurchargeBps: 0
        });
    }

    function _treasury() internal view override returns (address) {
        return treasury;
    }

    function setUp() public {
        _deployLab();
    }

    // ─── swap fees ──────────────────────────────────────────────────

    function test_buyExactIn_feeSplit() public {
        uint256 lpEqBefore = risk.lpEquity(hook.yPool(), hook.xTrader());

        _buy(trader, 1_000e6);

        // fee = 3 USDG off the top; net 997 fills at $200
        assertEq(synth.balanceOf(trader), 4.985e18, "synth out net of fee");
        assertEq(hook.accruedProtocolFees(), 1.5e6, "protocol takes 50% of 3 USDG");

        // yPool excludes accrued protocol fees
        assertEq(hook.yPool(), 20_998.5e18, "Y = 21,000 - 1.5 protocol");
        assertEq(risk.traderClaim(hook.xTrader()), 997e18, "claim grows by NET quote");

        // LP cut of the fee lands in equity
        uint256 lpEqAfter = risk.lpEquity(hook.yPool(), hook.xTrader());
        assertEq(lpEqAfter - lpEqBefore, 1.5e18, "LPs keep the other 1.5 USDG");
        assertBook();
    }

    function test_sellExactIn_feeSplit() public {
        _buy(trader, 1_000e6);
        uint256 quoteBefore = quoteToken.balanceOf(trader);

        _sell(trader, 4.985e18);

        // gross claim 997; fee 2.991; trader receives 994.009
        assertEq(quoteToken.balanceOf(trader) - quoteBefore, 994_009_000, "net quote out");
        assertEq(hook.accruedProtocolFees(), 1.5e6 + 1_495_500, "buy cut + sell cut");
        assertEq(hook.xTrader(), 0, "trader fully exited");

        // Round trip with no oracle move: trader loss == LP gain + protocol revenue
        uint256 traderLoss = 1_000e6 - 994_009_000;
        uint256 lpGainWad = risk.lpEquity(hook.yPool(), hook.xTrader()) - 20_000e18;
        assertEq(lpGainWad, (traderLoss - hook.accruedProtocolFees()) * 1e12, "LP keeps the rest");
        assertBook();
    }

    function test_buyExactOut_grossesUpInput() public {
        uint256 quoteBefore = quoteToken.balanceOf(trader);
        vm.prank(trader);
        swapRouter.swapTokensForExactTokens({
            amountOut: 5e18,
            amountInMax: type(uint128).max,
            zeroForOne: _buyDirection(),
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: trader,
            deadline: block.timestamp + 1
        });

        assertEq(synth.balanceOf(trader), 5e18, "exact synth out");
        // net quote = 1,000; gross = ceil(1,000 * 10000 / 9970) = 1,003.009028
        assertEq(quoteBefore - quoteToken.balanceOf(trader), 1_003_009_028, "gross quote in");
        assertEq(hook.accruedProtocolFees(), 1_504_514, "50% of the 3.009028 fee");
        assertEq(risk.traderClaim(hook.xTrader()), 1_000e18, "claim = net notional");
        assertBook();
    }

    function test_sellExactOut_burnsGross() public {
        _buy(trader, 1_000e6);
        uint256 synthBefore = synth.balanceOf(trader);

        vm.prank(trader);
        swapRouter.swapTokensForExactTokens({
            amountOut: 500e6,
            amountInMax: type(uint128).max,
            zeroForOne: _sellDirection(),
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: trader,
            deadline: block.timestamp + 1
        });

        // gross = ceil(500 * 10000 / 9970) = 501.504514; synth burned = gross / 200
        assertEq(synthBefore - synth.balanceOf(trader), 2.50752257e18, "synth in covers gross");
        assertBook();
    }

    function test_previewsMatchExecution() public {
        uint256 previewedSynth = lens.previewBuy(hook, 1_000e6);
        _buy(trader, 1_000e6);
        assertEq(synth.balanceOf(trader), previewedSynth, "previewBuy == fill");

        uint256 previewedQuote = lens.previewSell(hook, synth.balanceOf(trader));
        uint256 before = quoteToken.balanceOf(trader);
        _sell(trader, synth.balanceOf(trader));
        assertEq(quoteToken.balanceOf(trader) - before, previewedQuote, "previewSell == fill");
    }

    // ─── mint / redeem fees ─────────────────────────────────────────

    function test_firstLpPaysNoMintFee() public view {
        // _deployLab's initial 20,000 add minted 1:1 with zero fee (genesis waiver)
        assertEq(hook.totalShares(), 20_000e18, "no fee on the first LP");
        assertEq(hook.lpShares(lp), 20_000e18);
        assertEq(hook.accruedProtocolFees(), 0, "genesis deposit accrues nothing");
    }

    function test_secondLpPaysMintFee_toProtocol() public {
        (uint256 previewShares,) = lens.previewAddBacking(hook, 10_000e6);

        vm.prank(lp2);
        uint256 shares = hook.addBacking(10_000e6);

        // fee = 10 USDG; shares minted on the 9,990 net; fee accrues to the protocol
        assertEq(shares, 9_990e18, "shares on net of mint fee");
        assertEq(shares, previewShares, "previewAddBacking == mint");
        assertEq(hook.accruedProtocolFees(), 10e6, "deposit fee goes to the protocol");
        assertEq(hook.yPool(), 29_990e18, "Y excludes the accrued deposit fee");

        // Existing LP equity per share is untouched by the deposit
        assertEq(risk.lpEquity(hook.yPool(), hook.xTrader()), 29_990e18);

        hook.collectProtocolFees();
        assertEq(quoteToken.balanceOf(treasury), 10e6, "treasury got the deposit fee");
        assertBook();
    }

    function test_redeemFee_staysForRemainingLps() public {
        uint256 preview = lens.previewRemoveBacking(hook, 10_000e18);
        uint256 before = quoteToken.balanceOf(lp);

        vm.prank(lp);
        uint256 quoteOut = hook.removeBacking(10_000e18);

        // gross 10,000; fee 10 stays in Y for the remaining shares
        assertEq(quoteOut, 9_990e6, "net of redeem fee");
        assertEq(quoteOut, preview, "previewRemoveBacking == redeem");
        assertEq(quoteToken.balanceOf(lp) - before, 9_990e6);
        assertEq(hook.accruedProtocolFees(), 0, "not the last LP");
        assertEq(hook.yPool(), 10_010e18, "fee raises remaining LP equity");
        assertBook();
    }

    function test_lastLpRedeem_feeGoesToProtocol() public {
        vm.prank(lp);
        uint256 quoteOut = hook.removeBacking(20_000e18);

        assertEq(quoteOut, 19_980e6, "net of 20 USDG redeem fee");
        assertEq(hook.accruedProtocolFees(), 20e6, "last LP fee cannot strand: to protocol");
        assertEq(hook.totalShares(), 0);
        assertEq(hook.yPool(), 0, "Y empty; accrued excluded");

        uint256 collected = hook.collectProtocolFees();
        assertEq(collected, 20e6);
        assertEq(quoteToken.balanceOf(treasury), 20e6, "treasury got the fee");
        assertEq(hook.accruedProtocolFees(), 0);
    }

    // ─── LP sandwich around an oracle mark ──────────────────────────

    /// Attacker adds backing just before a trader-negative print and pulls right after.
    /// At a 0.1% underlying move, mint + redeem fees exceed the skim: the sandwich loses.
    function test_sandwichAroundMark_losesToFees() public {
        _buy(trader, 5_000e6);

        uint256 attackerStart = quoteToken.balanceOf(attacker);

        vm.prank(attacker);
        uint256 shares = hook.addBacking(20_000e6);

        // Underlying -0.1% -> synth -0.5%: trader claim shrinks, LP equity grows
        _setOracle(199.8e8);

        vm.prank(attacker);
        hook.removeBacking(shares);

        assertLt(
            quoteToken.balanceOf(attacker),
            attackerStart,
            "mint+redeem fees exceed the 0.1%-move skim"
        );
        assertBook();
    }

    // ─── zero-sum with fees ─────────────────────────────────────────

    /// Full lifecycle with an oracle move: buy, +1% mark, exit, LP exit, collect.
    /// Trader PnL + LP PnL + protocol revenue + hook dust must sum to zero.
    function test_pnlZeroSumWithFeesAndMark() public {
        uint256 traderStart = quoteToken.balanceOf(trader);
        uint256 lpStart = quoteToken.balanceOf(lp);

        _buy(trader, 1_000e6);
        _setOracle(202e8); // +1% underlying -> +5% synth
        _sell(trader, synth.balanceOf(trader));

        vm.prank(lp);
        hook.removeBacking(20_000e18); // last LP: redeem fee accrues to protocol

        hook.collectProtocolFees();

        int256 traderPnl = int256(quoteToken.balanceOf(trader)) - int256(traderStart);
        // The LP's 20,000 deposit happened in setUp, before the snapshot: subtract the basis.
        int256 lpPnl = int256(quoteToken.balanceOf(lp)) - int256(lpStart) - int256(uint256(20_000e6));
        int256 protocolRevenue = int256(quoteToken.balanceOf(treasury));
        int256 hookDust = int256(quoteToken.balanceOf(address(hook)));

        assertEq(traderPnl + lpPnl + protocolRevenue + hookDust, 0, "zero-sum with fees");
        assertGt(protocolRevenue, 0, "protocol earned swap + redeem cuts");
    }

    // ─── ownership / admin ──────────────────────────────────────────

    function test_ownerIsDeployerConfig() public view {
        assertEq(hook.owner(), address(this), "owner from FeeConfig");
        assertEq(hook.protocolTreasury(), treasury);
        assertEq(hook.swapFeeBps(), SWAP_FEE);
        assertEq(hook.protocolFeeBps(), PROTOCOL_FEE);
        assertEq(hook.mintFeeBps(), MINT_FEE);
        assertEq(hook.redeemFeeBps(), REDEEM_FEE);
    }

    function test_treasury_isReadLiveFromProtocol() public {
        assertEq(hook.protocolTreasury(), treasury);
        assertEq(hook.protocol(), address(protocolCfg));

        // Only the protocol owner moves it; the hook owner has no treasury control.
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        protocolCfg.setTreasury(attacker);

        protocolCfg.setTreasury(address(0xBEEF));
        assertEq(hook.protocolTreasury(), address(0xBEEF), "hook follows the protocol treasury");

        vm.expectRevert(FPoolsProtocol.ZeroAddress.selector);
        protocolCfg.setTreasury(address(0));
    }

    function test_collect_followsTreasuryChange() public {
        _buy(trader, 1_000e6);
        uint256 accrued = hook.accruedProtocolFees();
        protocolCfg.setTreasury(address(0xBEEF));
        hook.collectProtocolFees();
        assertEq(quoteToken.balanceOf(address(0xBEEF)), accrued);
        assertEq(quoteToken.balanceOf(treasury), 0);
    }

    function test_collectAll_batch() public {
        _buy(trader, 1_000e6);
        uint256 accrued = hook.accruedProtocolFees();
        address[] memory hooks = new address[](2);
        hooks[0] = address(hook);
        hooks[1] = address(0xDEAD); // not a hook: skipped, does not revert the batch
        vm.prank(attacker);
        assertEq(protocolCfg.collectAll(hooks), accrued);
        assertEq(quoteToken.balanceOf(treasury), accrued);
    }

    function test_transferOwnership() public {
        hook.transferOwnership(lp2);
        assertEq(hook.owner(), lp2);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        hook.sweepExcess(address(0xBEEF));
    }

    function test_collectProtocolFees_isPermissionlessButPinned() public {
        _buy(trader, 1_000e6);
        uint256 accrued = hook.accruedProtocolFees();
        assertGt(accrued, 0);

        // anyone can trigger; funds can only reach the treasury
        vm.prank(attacker);
        hook.collectProtocolFees();
        assertEq(quoteToken.balanceOf(treasury), accrued);
        assertEq(quoteToken.balanceOf(attacker), 1_000_000e6, "attacker gained nothing");

        vm.expectRevert(FPoolsHook.NothingToCollect.selector);
        hook.collectProtocolFees();
    }

    // ─── constructor validation ─────────────────────────────────────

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

    function test_constructor_rejectsFeeTooHigh() public {
        FPoolsHook.FeeConfig memory cfg = _feeConfig();
        cfg.swapFeeBps = 1001; // > 10% cap
        (bool ok, bytes4 sel) = _tryDeploy(cfg);
        assertFalse(ok);
        assertEq(sel, FPoolsHook.FeeTooHigh.selector);

        cfg = _feeConfig();
        cfg.protocolFeeBps = 10_001; // > 100% of swap fee
        (ok, sel) = _tryDeploy(cfg);
        assertFalse(ok);
        assertEq(sel, FPoolsHook.FeeTooHigh.selector);
    }

    function test_constructor_requiresTreasuryWhenProtocolEarns() public {
        FPoolsHook.FeeConfig memory cfg = _feeConfig();
        cfg.protocol = address(0);
        (bool ok, bytes4 sel) = _tryDeploy(cfg);
        assertFalse(ok);
        assertEq(sel, FPoolsHook.TreasuryRequired.selector);

        // Mint fee alone is protocol revenue now: treasury required
        cfg = _feeConfig();
        cfg.protocol = address(0);
        cfg.protocolFeeBps = 0;
        cfg.redeemFeeBps = 0;
        (ok, sel) = _tryDeploy(cfg);
        assertFalse(ok);
        assertEq(sel, FPoolsHook.TreasuryRequired.selector);

        // Swap fee with a 0% protocol split is pure LP revenue: treasury optional
        cfg = _feeConfig();
        cfg.protocol = address(0);
        cfg.protocolFeeBps = 0;
        cfg.mintFeeBps = 0;
        cfg.redeemFeeBps = 0;
        (ok,) = _tryDeploy(cfg);
        assertTrue(ok, "no protocol revenue path, treasury optional");
    }
}
