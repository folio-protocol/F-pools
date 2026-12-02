// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

contract MockDecToken {
    uint8 public decimals;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }
}

/// @notice Uniswap v3-shaped pool for TWAP tests. Set cumulatives; `observe` does not interpolate.
contract MockV3Pool {
    address public token0;
    address public token1;
    uint128 public liquidity = 1e18;
    int56 public tickCumulativeAgo;
    int56 public tickCumulativeNow;
    uint32 public expectedSecondsAgo;

    constructor(address token0_, address token1_) {
        token0 = token0_;
        token1 = token1_;
        expectedSecondsAgo = 3600;
    }

    function setLiquidity(uint128 next) external {
        liquidity = next;
    }

    function setCumulatives(int56 ago, int56 now_) external {
        tickCumulativeAgo = ago;
        tickCumulativeNow = now_;
    }

    function setExpectedSecondsAgo(uint32 secondsAgo) external {
        expectedSecondsAgo = secondsAgo;
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        require(secondsAgos.length == 2, "len");
        require(secondsAgos[0] == expectedSecondsAgo + 1, "window");
        require(secondsAgos[1] == 1, "lag");
        tickCumulatives = new int56[](2);
        secondsPerLiquidityCumulativeX128s = new uint160[](2);
        tickCumulatives[0] = tickCumulativeAgo;
        tickCumulatives[1] = tickCumulativeNow;
    }
}
