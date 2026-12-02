// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @notice What a hook needs from the protocol: where its protocol fees go.
interface IFPoolsProtocolConfig {
    function treasury() external view returns (address);
}

interface IProtocolFeeSource {
    function collectProtocolFees() external returns (uint256 amount);
}

/// @notice The one protocol-level control surface: a single treasury that every market's hook
/// reads when it pays out protocol fees, plus a batch collector. Deliberately tiny. It cannot
/// pause, upgrade, or reconfigure any market, and it never touches LP backing.
contract FPoolsProtocol is Ownable2Step {
    error ZeroAddress();

    address public treasury;

    event TreasurySet(address indexed treasury);

    constructor(address owner_, address treasury_) Ownable(owner_) {
        if (owner_ == address(0) || treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    /// @notice Redirect every market's protocol fees. Affects fees collected from now on.
    function setTreasury(address next) external onlyOwner {
        if (next == address(0)) revert ZeroAddress();
        treasury = next;
        emit TreasurySet(next);
    }

    /// @notice Pull accrued protocol fees from many hooks to the treasury. Permissionless: each
    /// hook only ever pays the treasury. Hooks with nothing to collect are skipped.
    function collectAll(address[] calldata hooks) external returns (uint256 total) {
        for (uint256 i; i < hooks.length; ++i) {
            // Low-level so a non-contract or reverting entry is skipped, not fatal to the batch.
            (bool ok, bytes memory ret) =
                hooks[i].call(abi.encodeCall(IProtocolFeeSource.collectProtocolFees, ()));
            if (ok && ret.length == 32) total += abi.decode(ret, (uint256));
        }
    }
}
