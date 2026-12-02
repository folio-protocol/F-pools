// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Fungible synthetic long token. Only the protocol hook may mint or burn.
/// Name and symbol are set at deploy time (e.g. "NVDAx5", "BTCx5", etc.)
///
/// `setMinter` is one-shot: the factory (or deploy script) points it at the hook
/// once. After that the minter cannot rotate, even if ownership is not yet
/// renounced.
contract FPoolsToken is ERC20, Ownable {
    error NotMinter();
    error MinterAlreadySet();
    error ZeroMinter();

    address public minter;

    event MinterSet(address indexed minter);

    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) Ownable(msg.sender) {}

    function setMinter(address next) external onlyOwner {
        if (minter != address(0)) revert MinterAlreadySet();
        if (next == address(0)) revert ZeroMinter();
        minter = next;
        emit MinterSet(next);
    }

    function mint(address to, uint256 amount) external {
        if (msg.sender != minter) revert NotMinter();
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        if (msg.sender != minter) revert NotMinter();
        _burn(from, amount);
    }
}
