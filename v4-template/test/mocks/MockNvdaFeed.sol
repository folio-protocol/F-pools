// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

contract MockNvdaFeed {
    uint8 public decimals = 8;
    int256 public answer = 200e8;
    uint256 public updatedAt;
    uint80 public roundId = 1;

    constructor() {
        updatedAt = block.timestamp;
    }

    function set(int256 next) external {
        answer = next;
        updatedAt = block.timestamp;
        unchecked {
            roundId++;
        }
    }

    function latestRoundData()
        external
        view
        returns (uint80, int256, uint256, uint256, uint80)
    {
        return (roundId, answer, updatedAt, updatedAt, roundId);
    }
}
