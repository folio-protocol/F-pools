// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {BaseTest} from "./utils/BaseTest.sol";
import {MockAgedOracle} from "./mocks/MockAgedOracle.sol";
import {MockOracle} from "./mocks/MockOracle.sol";

import {FPoolsToken} from "../src/FPoolsToken.sol";
import {RiskManager} from "../src/RiskManager.sol";
import {FPoolsHook} from "../src/FPoolsHook.sol";
import {FPoolsProtocol} from "../src/FPoolsProtocol.sol";
import {IOracle} from "../src/IOracle.sol";

/// @notice Stale-quote surcharge: `coef/1000 * L * sqrt(age+1)` bps, capped. Covers the formula,
/// leverage scaling, the cap, oracles without an age getter, LP exit while the feed is dark, and
/// the constructor bound.
contract FPoolsAgeFeesTest is BaseTest {
    uint32 internal constant COEF = 2300; // 2.3 bps per 1x per sqrt(second): ~1 sigma of NVDA
    uint16 internal constant CAP = 100;
    uint16 internal constant SWAP = 30;
    uint16 internal constant REDEEM = 10;

    FPoolsProtocol internal protocol;
    MockERC20 internal quoteToken;
    address internal lp = address(0xA11);

    function setUp() public {
        deployArtifactsAndLabel();
        protocol = new FPoolsProtocol(address(this), address(this));
        quoteToken = deployToken();
        vm.warp(1_700_000_000);
    }

    uint160 internal nonce;

    function _flags() internal returns (address) {
        return address(uint160(uint256(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG)) ^ (uint160(0x5555 + nonce++) << 144));
    }

    function _deploy(IOracle oracle, uint256 maxLev, uint32 coef, uint16 cap) internal returns (FPoolsHook hook) {
        FPoolsToken synth = new FPoolsToken("T", "T");
        RiskManager risk = new RiskManager(maxLev, oracle, 0);
        address flags = _flags();
        FPoolsHook.FeeConfig memory cfg = FPoolsHook.FeeConfig({
            swapFeeBps: SWAP, protocolFeeBps: 0, mintFeeBps: 0, redeemFeeBps: REDEEM,
            bandLowBps: 0, bandHighBps: 0, maxSurchargeBps: 0,
            owner: address(this), protocol: address(protocol), poolFee: 3000, tickSpacing: 60,
            ageFeeMilliBps: coef, maxAgeSurchargeBps: cap
        });
        deployCodeTo("FPoolsHook.sol:FPoolsHook", abi.encode(poolManager, synth, oracle, risk, quoteToken, cfg), flags);
        hook = FPoolsHook(flags);
        synth.setMinter(address(hook));
        risk.initialize(oracle.price(), oracle.price());
        risk.transferOwnership(address(hook));
        quoteToken.mint(lp, 1_000_000e18);
        vm.startPrank(lp);
        quoteToken.approve(address(hook), type(uint256).max);
        hook.addBacking(10_000e18);
        vm.stopPrank();
    }

    function test_disabled_noSurcharge() public {
        MockAgedOracle o = new MockAgedOracle(200e18, 120);
        FPoolsHook h = _deploy(o, 5e18, 0, 0);
        skip(50);
        assertEq(h.feeBps(0, 1_000e18), SWAP);
    }

    function test_formula_freshAndAged_5x() public {
        MockAgedOracle o = new MockAgedOracle(200e18, 120);
        FPoolsHook h = _deploy(o, 5e18, COEF, CAP);
        // age 0 -> sqrt(1)=1 -> 2300*5/1000 = 11.5 -> 11
        assertEq(h.oracleAgeSeconds(), 0);
        assertEq(h.feeBps(0, 1_000e18), SWAP + 11);
        // age 3 -> sqrt(4)=2 -> 23
        skip(3);
        assertEq(h.feeBps(0, 1_000e18), SWAP + 23);
        // age 99 -> sqrt(100)=10 -> 115 -> capped at 100
        skip(96);
        assertEq(h.feeBps(0, 1_000e18), SWAP + CAP);
    }

    function test_sqrtNotLinear() public {
        MockAgedOracle o = new MockAgedOracle(200e18, 600);
        FPoolsHook h = _deploy(o, 5e18, 1000, 900); // wide cap so it never binds
        skip(3);
        uint256 a4 = h.feeBps(0, 1e18) - SWAP; // sqrt(4)
        skip(96);
        uint256 a100 = h.feeBps(0, 1e18) - SWAP; // sqrt(100)
        assertApproxEqAbs(a100, a4 * 5, 1, "4x..100x age is 5x fee, not 25x");
    }

    function test_scalesWithLeverage_and_caps() public {
        FPoolsHook h5 = _deploy(new MockAgedOracle(200e18, 120), 5e18, COEF, CAP);
        FPoolsHook h500 = _deploy(new MockAgedOracle(200e18, 120), 500e18, COEF, CAP);
        // 5x: 11 bps at age 0. 500x: 1150 bps uncapped -> cap.
        assertEq(h5.feeBps(0, 1e18), SWAP + 11);
        assertEq(h500.feeBps(0, 1e18), SWAP + CAP);
    }

    function test_noAgeGetter_noSurcharge() public {
        FPoolsHook h = _deploy(new MockOracle(200e18), 500e18, COEF, CAP);
        assertEq(h.oracleAgeSeconds(), type(uint256).max);
        assertEq(h.feeBps(0, 1e18), SWAP);
    }

    function test_lpExit_whileFeedDark_paysCap() public {
        MockAgedOracle o = new MockAgedOracle(200e18, 120);
        FPoolsHook h = _deploy(o, 5e18, COEF, CAP);
        skip(1 days); // feed dark: price() reverts, age is huge
        vm.expectRevert();
        o.price();
        uint256 before = quoteToken.balanceOf(lp);
        uint256 sh = h.sharesOf(lp);
        vm.prank(lp);
        uint256 out = h.removeBacking(sh);
        // sole LP: gross 10,000; fee = (10 + 100) bps -> goes to the protocol
        assertEq(out, 10_000e18 - 10_000e18 * (REDEEM + CAP) / 10_000, "exit pays redeem + cap");
        assertEq(quoteToken.balanceOf(lp) - before, out);
    }

    function test_constructor_rejectsFeeAboveCap() public {
        FPoolsToken synth = new FPoolsToken("T", "T");
        MockAgedOracle o = new MockAgedOracle(200e18, 120);
        RiskManager risk = new RiskManager(5e18, o, 0);
        address flags = _flags();
        FPoolsHook.FeeConfig memory cfg = FPoolsHook.FeeConfig({
            swapFeeBps: SWAP, protocolFeeBps: 0, mintFeeBps: 0, redeemFeeBps: 0,
            bandLowBps: 0, bandHighBps: 0, maxSurchargeBps: 0,
            owner: address(this), protocol: address(protocol), poolFee: 3000, tickSpacing: 60,
            ageFeeMilliBps: COEF, maxAgeSurchargeBps: 10_000 // 30 + 10000 > 1000 cap
        });
        vm.expectRevert();
        this.tryDeploy(abi.encode(poolManager, synth, o, risk, quoteToken, cfg), flags);
    }

    function tryDeploy(bytes memory args, address flags) external {
        deployCodeTo("FPoolsHook.sol:FPoolsHook", args, flags);
    }
}
