// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Send USDG to PoolManager so FPools hook `take()` can settle buys (see test setup).
/// @dev Run once after deploy: approve + transfer from your LP wallet. Amount is native USDG (6 dec).
contract SeedPoolManagerScript is Script {
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;

    function run() external {
        uint256 amount = vm.envOr("SEED_USDG_AMOUNT", uint256(500e6)); // default 500 USDG
        vm.startBroadcast();
        IERC20(USDG).transfer(POOL_MANAGER, amount);
        vm.stopBroadcast();
        console2.log("Transferred USDG to PoolManager:", amount);
    }
}
