// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {TwapOracleAdapter} from "../src/TwapOracleAdapter.sol";

/// @notice Live PONS/USDG v3 TWAP. Skips unless `forge test --fork-url` is chain 4663.
/// Run: forge test --fork-url "$RPC_URL" --match-contract TwapOracleForkTest -vvv
contract TwapOracleForkTest is Test {
    address constant PONS_USDG_V3 = 0x7A192E71564ec66eE0763e328a3Ac274942dE4e1;
    address constant PONS = 0x39dBED3a2bd333467115dE45665cC57F813C4571;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    uint32 constant WINDOW = 3600;
    uint128 constant MIN_LIQ = 1e17;

    modifier onRobinhoodFork() {
        if (block.chainid != 4663) return;
        _;
    }

    function test_ponsOneHourTwapInSaneRange() public onRobinhoodFork {
        TwapOracleAdapter oracle = new TwapOracleAdapter(PONS_USDG_V3, PONS, USDG, WINDOW, MIN_LIQ);
        uint256 p = oracle.price();
        // PONS has been ~$0.3–$2 in recent prints; keep a wide band so the test is about wiring.
        assertGt(p, 0.01e18, "PONS TWAP too low");
        assertLt(p, 50e18, "PONS TWAP too high");
    }

    function test_ponsTwentyFourHourObserveDoesNotRevert() public onRobinhoodFork {
        TwapOracleAdapter oracle = new TwapOracleAdapter(PONS_USDG_V3, PONS, USDG, 86400, MIN_LIQ);
        assertGt(oracle.price(), 0);
    }

    function test_ponsSixtySecondObserveDoesNotRevert() public onRobinhoodFork {
        TwapOracleAdapter oracle = new TwapOracleAdapter(PONS_USDG_V3, PONS, USDG, 60, MIN_LIQ);
        uint256 p = oracle.price();
        assertGt(p, 0.01e18, "PONS 60s TWAP too low");
        assertLt(p, 50e18, "PONS 60s TWAP too high");
    }
}
