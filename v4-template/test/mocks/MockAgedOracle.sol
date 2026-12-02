// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IOracle} from "../../src/IOracle.sol";

/// @notice Settable oracle that, like DataStreamsOracleAdapter, exposes its last observation time
/// and reverts `price()` once the observation is older than `maxAge`.
contract MockAgedOracle is IOracle {
    error StalePrice();

    uint256 public current;
    uint32 public lastObservationsTimestamp;
    uint32 public maxAge;

    constructor(uint256 initial, uint32 maxAge_) {
        current = initial;
        maxAge = maxAge_;
        lastObservationsTimestamp = uint32(block.timestamp);
    }

    function push(uint256 next) external {
        current = next;
        lastObservationsTimestamp = uint32(block.timestamp);
    }

    function price() external view returns (uint256) {
        if (block.timestamp > uint256(lastObservationsTimestamp) + maxAge) revert StalePrice();
        return current;
    }
}
