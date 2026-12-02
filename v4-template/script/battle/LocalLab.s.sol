// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {Deployers} from "../../test/utils/Deployers.sol";
import {MockNvdaFeed} from "../../test/mocks/MockNvdaFeed.sol";
import {FPoolsToken} from "../../src/FPoolsToken.sol";
import {OracleAdapter, IAggregatorV3} from "../../src/OracleAdapter.sol";
import {RiskManager} from "../../src/RiskManager.sol";
import {FPoolsHook} from "../../src/FPoolsHook.sol";
import {FPoolsHookFlags} from "../../src/FPoolsHookFlags.sol";
import {FPoolsProtocol} from "../../src/FPoolsProtocol.sol";
import {FPoolsLens} from "../../src/FPoolsLens.sol";

/// @notice Interactive local lab on Anvil. Mock 6-decimal quote + controllable feed.
///
///   anvil
///   forge script script/battle/LocalLab.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
///     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
///
/// (The key is Anvil's publicly known default account #0; never use it on a real network.)
///
/// Then poke with cast (feed.set, hook.sync, addBacking, poolHealth).
contract LocalLab is Script, Deployers {
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    function _etch(address target, bytes memory bytecode) internal override {
        vm.etch(target, bytecode);
    }

    function run() external {
        require(block.chainid == 31337, "anvil only");

        vm.startBroadcast();
        deployArtifacts();

        MockERC20 quote = new MockERC20("USDG", "USDG", 6);
        FPoolsToken synth = new FPoolsToken("NVDAx5", "NVDAx5");
        MockNvdaFeed feed = new MockNvdaFeed();
        OracleAdapter oracle = new OracleAdapter(
            IAggregatorV3(address(feed)), 259200, address(0), IAggregatorV3(address(0)), 0
        );
        RiskManager risk = new RiskManager(5e18, oracle, 0);

        // Zero fees: the lab mirrors the exact-wei battle tests, not production fee policy.
        FPoolsHook.FeeConfig memory feeCfg = FPoolsHook.FeeConfig({
            swapFeeBps: 0,
            protocolFeeBps: 0,
            mintFeeBps: 0,
            redeemFeeBps: 0,
            bandLowBps: 0, bandHighBps: 0, maxSurchargeBps: 0,
            owner: msg.sender,
            protocol: address(new FPoolsProtocol(msg.sender, msg.sender)),
            poolFee: 3000,
            tickSpacing: 60,
            ageFeeMilliBps: 0,
            maxAgeSurchargeBps: 0
        });

        uint160 flags = FPoolsHookFlags.permissionFlags();
        bytes memory constructorArgs = abi.encode(poolManager, synth, oracle, risk, quote, feeCfg);
        (address hookAddress, bytes32 salt) =
            HookMiner.find(CREATE2_DEPLOYER, flags, type(FPoolsHook).creationCode, constructorArgs);

        FPoolsHook hook =
            new FPoolsHook{salt: salt}(poolManager, synth, oracle, risk, IERC20(address(quote)), feeCfg);
        require(address(hook) == hookAddress, "hook address");

        synth.setMinter(address(hook));
        risk.initialize(oracle.price(), oracle.price());
        risk.transferOwnership(address(hook));

        (Currency c0, Currency c1) = address(synth) < address(quote)
            ? (Currency.wrap(address(synth)), Currency.wrap(address(quote)))
            : (Currency.wrap(address(quote)), Currency.wrap(address(synth)));
        poolManager.initialize(
            PoolKey({currency0: c0, currency1: c1, fee: 3000, tickSpacing: 60, hooks: IHooks(hook)}),
            TickMath.getSqrtPriceAtTick(0)
        );

        quote.mint(address(poolManager), 1_000_000e6);

        quote.mint(msg.sender, 1_000_000e6);
        quote.approve(address(hook), type(uint256).max);
        hook.addBacking(20_000e6);
        FPoolsLens lens = new FPoolsLens();
        vm.stopBroadcast();

        console2.log("PoolManager", address(poolManager));
        console2.log("SwapRouter", address(swapRouter));
        console2.log("Quote (6 dec)", address(quote));
        console2.log("Synth", address(synth));
        console2.log("Feed  (feed.set(int256))", address(feed));
        console2.log("Oracle", address(oracle));
        console2.log("Risk", address(risk));
        console2.log("Hook", address(hook));
        console2.log("Lens", address(lens));
        console2.log("P_target", risk.lastTargetPrice());
        console2.log("yPool", hook.yPool());
    }
}
