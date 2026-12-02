// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IOracle} from "../../src/IOracle.sol";

/// @notice Settable WAD price. Can be switched to revert like a stale production adapter.
contract MockOracle is IOracle {
    error Stale();

    uint256 public current;
    bool public stale;

    constructor(uint256 initial) {
        current = initial;
    }

    function set(uint256 next) external {
        current = next;
    }

    function setStale(bool next) external {
        stale = next;
    }

    function price() external view returns (uint256) {
        if (stale) revert Stale();
        return current;
    }
}
