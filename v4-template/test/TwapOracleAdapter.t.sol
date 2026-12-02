// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {TwapOracleAdapter} from "../src/TwapOracleAdapter.sol";
import {MockDecToken, MockV3Pool} from "./mocks/MockV3Pool.sol";

contract TwapOracleAdapterTest is Test {
    uint32 internal constant WINDOW = 3600;

    MockDecToken internal base;
    MockDecToken internal quote;
    MockV3Pool internal pool;
    TwapOracleAdapter internal oracle;

    function setUp() public {
        base = new MockDecToken(18);
        quote = new MockDecToken(18);
        address t0 = address(base) < address(quote) ? address(base) : address(quote);
        address t1 = address(base) < address(quote) ? address(quote) : address(base);
        pool = new MockV3Pool(t0, t1);
        oracle = new TwapOracleAdapter(address(pool), address(base), address(quote), WINDOW, 1);
        // tick 0 for `WINDOW` seconds
        pool.setCumulatives(0, 0);
    }

    function test_observeUsesWindowPlusOneThenOne() public view {
        // Mock reverts unless secondsAgos == [WINDOW+1, 1] (current block excluded).
        assertEq(oracle.price(), 1e18);
    }

    function test_tickZeroEighteenDecimalsIsOneWad() public view {
        assertEq(oracle.price(), 1e18);
    }

    function test_roundsMeanTickTowardNegativeInfinity() public {
        // Uniswap OracleLibrary: delta=-10001, window=100 → -100, then -- → -101
        pool.setCumulatives(0, -10001);
        pool.setExpectedSecondsAgo(100);
        TwapOracleAdapter shortWindow =
            new TwapOracleAdapter(address(pool), address(base), address(quote), 100, 1);
        uint256 rounded = shortWindow.price();

        pool.setCumulatives(0, -10000);
        uint256 exact = shortWindow.price();
        assertTrue(rounded != exact, "inexact negative mean must round down a tick");
    }

    function test_thinLiquidityReverts() public {
        pool.setLiquidity(0);
        vm.expectRevert(TwapOracleAdapter.ThinLiquidity.selector);
        oracle.price();
    }

    function test_zeroWindowReverts() public {
        vm.expectRevert(TwapOracleAdapter.ZeroWindow.selector);
        new TwapOracleAdapter(address(pool), address(base), address(quote), 0, 1);
    }

    function test_badPoolTokensRevert() public {
        MockDecToken other = new MockDecToken(18);
        vm.expectRevert(TwapOracleAdapter.BadPoolTokens.selector);
        new TwapOracleAdapter(address(pool), address(base), address(other), WINDOW, 1);
    }

    function test_sixDecimalQuoteScalesToWad() public {
        MockDecToken base6 = new MockDecToken(18);
        MockDecToken quote6 = new MockDecToken(6);
        address t0 = address(base6) < address(quote6) ? address(base6) : address(quote6);
        address t1 = address(base6) < address(quote6) ? address(quote6) : address(base6);
        MockV3Pool pool6 = new MockV3Pool(t0, t1);
        pool6.setCumulatives(0, 0);
        pool6.setExpectedSecondsAgo(WINDOW);
        TwapOracleAdapter o =
            new TwapOracleAdapter(address(pool6), address(base6), address(quote6), WINDOW, 1);
        // tick 0 is 1 wei quote per 1 wei base → 1e18 quote wei for 1e18 base → * 1e12
        assertEq(o.price(), 1e30);
    }
}
