// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IV4Router} from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {ActionConstants} from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";
import {FPoolsToken} from "../src/FPoolsToken.sol";
import {V4RouterDeployer} from "hookmate/artifacts/V4Router.sol";
import {Plan, Planner} from "@uniswap/v4-periphery/test/shared/Planner.sol";

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

contract FPoolsMainnetSwapTest is Test {
    using Planner for Plan;

    address constant PM = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant SYNTH = 0x5B9c89050017be582400Eb0faC0a61c3Bc887930;
    address constant HOOK = 0xd8b4e3F317A755bC9CBEDb9D68D8069B24d11688;
    address constant UNIVERSAL_ROUTER = 0x8876789976dEcBfCbBbe364623C63652db8C0904;
    address constant UNIVERSAL_ROUTER_ALT = 0x06AfBA43Fd06227fA663b0DAecF536f6EaA6bf99;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint8 constant CMD_V4_SWAP = 0x10;

    PoolKey internal poolKey;
    address internal trader = address(0xBEEF);

    function setUp() public {
        poolKey = PoolKey({
            currency0: Currency.wrap(USDG),
            currency1: Currency.wrap(SYNTH),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(HOOK)
        });
    }

    // ═══════════════════════════════════════════════════════════════
    //  BASELINE: hookmate router (known-good)
    // ═══════════════════════════════════════════════════════════════

    function test_hookmate_baseline() public {
        _seedPM(1_000_000e6);
        address router = V4RouterDeployer.deploy(PM, PERMIT2);
        _fundAndApprove(trader, router);
        uint256 before = IERC20(SYNTH).balanceOf(trader);
        vm.prank(trader);
        IUniswapV4Router04(payable(router)).swapExactTokensForTokens({
            amountIn: 1e6, amountOutMin: 0, zeroForOne: true, poolKey: poolKey,
            hookData: "", receiver: trader, deadline: block.timestamp + 600
        });
        console2.log("[hookmate] synth:", IERC20(SYNTH).balanceOf(trader) - before);
        assertGt(IERC20(SYNTH).balanceOf(trader), before);
    }

    // ═══════════════════════════════════════════════════════════════
    //  V2.1.1 UNIVERSAL ROUTER — WORKING TESTS
    // ═══════════════════════════════════════════════════════════════

    /// @notice V2.1.1 full plan: SWAP + SETTLE_ALL + TAKE_ALL (with PM seed).
    ///         This is the canonical working UR swap.
    function test_v211_fullSwap() public {
        _fundAndApprove(trader, UNIVERSAL_ROUTER);
        _seedPM(1_000_000e6);

        Plan memory plan = Planner.init();
        plan = plan.add(Actions.SWAP_EXACT_IN_SINGLE, _encodeV211SwapParams(uint128(1e6), 0));
        plan = plan.add(Actions.SETTLE_ALL, abi.encode(Currency.wrap(USDG), type(uint256).max));
        plan = plan.add(Actions.TAKE_ALL, abi.encode(Currency.wrap(SYNTH), uint256(0)));
        bytes memory v4Data = plan.encode();

        _tryV4SwapVerbose("v211-full", v4Data);

        uint256 synthBal = IERC20(SYNTH).balanceOf(trader);
        console2.log("[v211-full] trader synth:", synthBal);
        assertGt(synthBal, 0, "trader should have received synth");
    }

    /// @notice V2.1.1 with ALT UR address (both are V2.1.1).
    function test_v211_altUR() public {
        _fundAndApproveAddr(trader, UNIVERSAL_ROUTER_ALT);
        _seedPM(1_000_000e6);

        Plan memory plan = Planner.init();
        plan = plan.add(Actions.SWAP_EXACT_IN_SINGLE, _encodeV211SwapParams(uint128(1e6), 0));
        plan = plan.add(Actions.SETTLE_ALL, abi.encode(Currency.wrap(USDG), type(uint256).max));
        plan = plan.add(Actions.TAKE_ALL, abi.encode(Currency.wrap(SYNTH), uint256(0)));
        bytes memory v4Data = plan.encode();

        bytes memory commands = abi.encodePacked(CMD_V4_SWAP);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = v4Data;

        vm.prank(trader);
        (bool ok, bytes memory ret) = UNIVERSAL_ROUTER_ALT.call(
            abi.encodeWithSelector(IUniversalRouter.execute.selector, commands, inputs, block.timestamp + 3600)
        );
        console2.log("[v211-altUR] success:", ok);
        console2.log("[v211-altUR] retLen:", ret.length);
        assertTrue(ok, "alt UR swap should succeed");
    }

    // ═══════════════════════════════════════════════════════════════
    //  ISSUE 1 — PM FLOAT PROBLEM
    // ═══════════════════════════════════════════════════════════════

    /// @notice V2.1.1 full swap WITHOUT PM seed, PM drained to 0.
    ///         Demonstrates Issue 1: hook calls poolManager.take(USDG) in beforeSwap
    ///         before the trader has settled → reverts because PM has no USDG.
    function test_v211_fullSwap_noFloat() public {
        _fundAndApprove(trader, UNIVERSAL_ROUTER);
        _drainPM(); // zero out PM's USDG — simulate no float

        Plan memory plan = Planner.init();
        plan = plan.add(Actions.SWAP_EXACT_IN_SINGLE, _encodeV211SwapParams(uint128(1e6), 0));
        plan = plan.add(Actions.SETTLE_ALL, abi.encode(Currency.wrap(USDG), type(uint256).max));
        plan = plan.add(Actions.TAKE_ALL, abi.encode(Currency.wrap(SYNTH), uint256(0)));
        bytes memory v4Data = plan.encode();

        _tryV4SwapVerbose("noFloat", v4Data);
        // Expected: FAIL — the hook can't take USDG from PM without a float
        assertEq(IERC20(SYNTH).balanceOf(trader), 0, "should NOT have received synth");
    }

    /// @notice SETTLE-before-SWAP ordering: user funds arrive at PM before the swap.
    ///         PM is drained to 0. If this works, SETTLE-before-SWAP solves Issue 1.
    function test_v211_settleBeforeSwap_noFloat() public {
        _fundAndApprove(trader, UNIVERSAL_ROUTER);
        _drainPM(); // zero out PM's USDG

        Plan memory plan = Planner.init();
        // Step 1: SETTLE first — push user USDG onto PM
        plan = plan.add(Actions.SETTLE, abi.encode(Currency.wrap(USDG), uint256(1e6), true));
        // Step 2: SWAP — hook's beforeSwap calls poolManager.take(USDG)
        plan = plan.add(Actions.SWAP_EXACT_IN_SINGLE, _encodeV211SwapParams(uint128(1e6), 0));
        // Step 3: TAKE output
        plan = plan.add(Actions.TAKE_ALL, abi.encode(Currency.wrap(SYNTH), uint256(0)));
        bytes memory v4Data = plan.encode();

        _tryV4SwapVerbose("settle-first-noFloat", v4Data);

        uint256 synthBal = IERC20(SYNTH).balanceOf(trader);
        console2.log("[settle-first-noFloat] trader synth:", synthBal);
        assertGt(synthBal, 0, "SETTLE-before-SWAP should work without PM float");
    }

    /// @notice SETTLE-before-SWAP with PM seed as control — both should produce same result.
    function test_v211_settleBeforeSwap_withSeed() public {
        _fundAndApprove(trader, UNIVERSAL_ROUTER);
        _seedPM(1_000_000e6);

        Plan memory plan = Planner.init();
        plan = plan.add(Actions.SETTLE, abi.encode(Currency.wrap(USDG), uint256(1e6), true));
        plan = plan.add(Actions.SWAP_EXACT_IN_SINGLE, _encodeV211SwapParams(uint128(1e6), 0));
        plan = plan.add(Actions.TAKE_ALL, abi.encode(Currency.wrap(SYNTH), uint256(0)));
        bytes memory v4Data = plan.encode();

        _tryV4SwapVerbose("settle-first-withSeed", v4Data);

        uint256 synthBal = IERC20(SYNTH).balanceOf(trader);
        console2.log("[settle-first-withSeed] trader synth:", synthBal);
        assertGt(synthBal, 0, "trader should have received synth");
    }

    // ═══════════════════════════════════════════════════════════════
    //  V2.1.1 ENCODING HELPER
    // ═══════════════════════════════════════════════════════════════

    /// @notice Encode SWAP_EXACT_IN_SINGLE with V2.1.1 struct (includes minHopPriceX36).
    ///         Must be abi.encode of the FULL struct (with offset prefix for dynamic type).
    function _encodeV211SwapParams(uint128 amountIn, uint128 amountOutMin) internal view returns (bytes memory) {
        // V2.1.1 ExactInputSingleParams = (PoolKey, bool, uint128, uint128, uint256, bytes)
        // CalldataDecoder dereferences an offset prefix: swapParams := params.offset + calldataload(params.offset)
        // So we must produce abi.encode((tuple)) format with the 0x20 offset prefix.

        bytes memory structBody = abi.encode(
            poolKey.currency0, poolKey.currency1, poolKey.fee, poolKey.tickSpacing,
            poolKey.hooks, true, amountIn, amountOutMin,
            uint256(0), // minHopPriceX36
            bytes("")   // hookData
        );

        return abi.encodePacked(bytes32(uint256(0x20)), structBody);
    }

    // ═══════════════════════════════════════════════════════════════
    //  COMMON HELPERS
    // ═══════════════════════════════════════════════════════════════

    function _tryV4SwapVerbose(string memory label, bytes memory v4Data) internal {
        bytes memory commands = abi.encodePacked(CMD_V4_SWAP);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = v4Data;

        vm.prank(trader);
        (bool ok, bytes memory ret) = UNIVERSAL_ROUTER.call(
            abi.encodeWithSelector(
                IUniversalRouter.execute.selector,
                commands, inputs, block.timestamp + 3600
            )
        );

        if (ok) {
            console2.log(string.concat("[", label, "] OK!"));
        } else {
            console2.log(string.concat("[", label, "] FAIL retLen:"), ret.length);
            if (ret.length >= 4) {
                bytes4 sel;
                assembly { sel := mload(add(ret, 32)) }
                console2.logBytes4(sel);
            }
            if (ret.length > 4 && ret.length <= 256) {
                console2.logBytes(ret);
            }
        }
    }

    function _seedPM(uint256 q) internal { deal(USDG, PM, q); }

    function _drainPM() internal { deal(USDG, PM, 0); }

    function _fundAndApprove(address user, address spender) internal {
        deal(USDG, user, 100e6);
        vm.startPrank(user);
        IERC20(USDG).approve(PERMIT2, type(uint256).max);
        IPermit2(PERMIT2).approve(USDG, spender, type(uint160).max, type(uint48).max);
        IERC20(USDG).approve(spender, type(uint256).max);
        vm.stopPrank();
    }

    function _fundAndApproveAddr(address user, address spender) internal {
        deal(USDG, user, 100e6);
        vm.startPrank(user);
        IERC20(USDG).approve(PERMIT2, type(uint256).max);
        IPermit2(PERMIT2).approve(USDG, spender, type(uint160).max, type(uint48).max);
        IERC20(USDG).approve(spender, type(uint256).max);
        vm.stopPrank();
    }
}
