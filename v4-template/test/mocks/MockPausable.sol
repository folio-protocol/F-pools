// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Minimal `oraclePaused()` target for OracleAdapter pause-guard tests.
contract MockPausable {
    bool public oraclePaused;

    function setPaused(bool next) external {
        oraclePaused = next;
    }
}
