// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {OracleAdapter, IAggregatorV3} from "../src/OracleAdapter.sol";
import {MockNvdaFeed} from "./mocks/MockNvdaFeed.sol";

contract OracleAdapterWeekdayTest is Test {
    MockNvdaFeed internal feed;
    OracleAdapter internal oracle;

    uint256 internal constant WEEKDAY = 7200;
    uint256 internal constant WEEKEND = 3 days;

    function setUp() public {
        feed = new MockNvdaFeed();
        oracle = new OracleAdapter(IAggregatorV3(address(feed)), WEEKEND, address(0), IAggregatorV3(address(0)), WEEKDAY);
    }

    function test_weekday_staleAfterWeekdayWindow() public {
        // Wednesday 16 Sep 2026 12:00 UTC — stays weekday after +2h.
        vm.warp(1_789_560_000);
        feed.set(200e8);
        vm.warp(block.timestamp + WEEKDAY + 1);
        vm.expectRevert(OracleAdapter.StalePrice.selector);
        oracle.price();
    }

    function test_weekend_allowsLongerStaleness() public {
        // Saturday 19 Sep 2026 00:00 UTC ≈ 1758240000? Use known Saturday:
        // 1970-01-03 was Saturday. timestamp 2 days.
        vm.warp(2 days);
        feed.set(200e8);
        vm.warp(block.timestamp + WEEKDAY + 1);
        uint256 p = oracle.price();
        assertEq(p, 200e18);
    }
}
