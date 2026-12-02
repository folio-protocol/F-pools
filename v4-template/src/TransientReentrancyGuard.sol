// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Reentrancy guard on a transient-storage slot (EIP-1153, Cancun). No SSTORE refunds
/// to reason about and about 4k gas cheaper than a storage guard. The slot is cleared by the EVM
/// at the end of every transaction, so a revert or an early exit can never leave it locked.
abstract contract TransientReentrancyGuard {
    error ReentrantCall();

    /// @dev keccak256("fpools.transient.reentrancy.guard") - 1
    bytes32 private constant _SLOT = 0x100bca8507f622b23c14baa0c26c648d6da5683c33722b94b08d3424f6ba620f;

    modifier nonReentrant() {
        bytes32 slot = _SLOT;
        uint256 entered;
        assembly {
            entered := tload(slot)
            if iszero(entered) { tstore(slot, 1) }
        }
        if (entered != 0) revert ReentrantCall();
        _;
        assembly {
            tstore(slot, 0)
        }
    }
}
