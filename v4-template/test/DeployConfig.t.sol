// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

contract DeployConfigTest is Test {
    function test_stockConfigsKeepChainlinkFields() public view {
        _assertStock("script/config/tsla.json");
        _assertStock("script/config/nvda.json");
        _assertStock("script/config/robinhood.json");
    }

    function test_ponsConfigIsCryptoTwap() public view {
        string memory json = vm.readFile("script/config/pons.json");
        assertEq(vm.parseJsonString(json, ".oracleKind"), "crypto");
        assertEq(vm.parseJsonAddress(json, ".twapPool"), 0x7A192E71564ec66eE0763e328a3Ac274942dE4e1);
        assertEq(vm.parseJsonAddress(json, ".underlyingToken"), 0x39dBED3a2bd333467115dE45665cC57F813C4571);
        assertEq(vm.parseJsonAddress(json, ".quoteToken"), 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168);
        assertEq(vm.parseJsonUint(json, ".twapWindow"), 3600);
        assertEq(vm.parseJsonUint(json, ".minLiquidity"), 1e17);
        assertEq(vm.parseJsonString(json, ".synthSymbol"), "PONSx5");
    }

    function test_pons60ConfigIsCryptoTwap() public view {
        string memory json = vm.readFile("script/config/pons-60.json");
        assertEq(vm.parseJsonString(json, ".oracleKind"), "crypto");
        assertEq(vm.parseJsonAddress(json, ".twapPool"), 0x7A192E71564ec66eE0763e328a3Ac274942dE4e1);
        assertEq(vm.parseJsonUint(json, ".twapWindow"), 60);
        assertEq(vm.parseJsonString(json, ".synthSymbol"), "PONSx5-60s");
    }

    function test_allConfigsCarryFeeFields() public view {
        _assertFees("script/config/tsla.json");
        _assertFees("script/config/nvda.json");
        _assertFees("script/config/robinhood.json");
        _assertFees("script/config/pons.json");
        _assertFees("script/config/pons-60.json");
    }

    function _assertStock(string memory path) internal view {
        string memory json = vm.readFile(path);
        assertEq(vm.parseJsonString(json, ".oracleKind"), "stock");
        assertTrue(vm.parseJsonAddress(json, ".chainlinkFeed") != address(0));
        assertGt(vm.parseJsonUint(json, ".maxStaleness"), 0);
        assertEq(vm.parseJsonUint(json, ".maxWeekdayStaleness"), 7200);
        vm.parseJsonAddress(json, ".tokenForPauseCheck");
        vm.parseJsonAddress(json, ".sequencerFeed");
    }

    /// @dev DeployFPools.s.sol parses these unconditionally; hook caps: rates <= 1000,
    /// protocol split <= 10000. Zero treasury = deploy script substitutes the broadcaster.
    function _assertFees(string memory path) internal view {
        string memory json = vm.readFile(path);
        assertLe(vm.parseJsonUint(json, ".swapFeeBps"), 1000);
        assertLe(vm.parseJsonUint(json, ".protocolFeeBps"), 10_000);
        assertLe(vm.parseJsonUint(json, ".mintFeeBps"), 1000);
        assertLe(vm.parseJsonUint(json, ".redeemFeeBps"), 1000);
        vm.parseJsonAddress(json, ".protocolTreasury");
    }
}
