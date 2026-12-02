// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice TESTNET ONLY. Open-mint 6-decimal stand-in for USDG (which does not exist on Robinhood testnet).
contract TestnetUSDG is ERC20 {
    constructor() ERC20("Testnet USDG", "tUSDG") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract DeployTestnetUSDGScript is Script {
    function run() external returns (TestnetUSDG usdg) {
        require(block.chainid == 46630, "testnet only");
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        usdg = new TestnetUSDG();
        usdg.mint(deployer, 1_000_000e6);
        vm.stopBroadcast();
        console2.log("TestnetUSDG", address(usdg));
    }
}
