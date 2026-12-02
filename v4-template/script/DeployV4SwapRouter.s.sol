// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {V4RouterDeployer} from "hookmate/artifacts/V4Router.sol";

/// @notice Deploy hookmate V4 single-pool router (same interface FPools tests use).
/// @dev Robinhood has Universal Router but FPools swaps are validated against hookmate V4Router.
contract DeployV4SwapRouterScript is Script {
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    function run() external {
        vm.startBroadcast();
        address router = V4RouterDeployer.deploy(POOL_MANAGER, PERMIT2);
        vm.stopBroadcast();
        console2.log("V4SwapRouter:", router);
    }
}
