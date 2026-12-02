// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Underlying/USD price in WAD (1e18). Shared by Chainlink and Uniswap v3 TWAP adapters.
interface IOracle {
    function price() external view returns (uint256);
}
