// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {Plan, Planner} from "@uniswap/v4-periphery/test/shared/Planner.sol";

interface IHookLite {
    function synth() external view returns (address);
    function quote() external view returns (address);
    function addBacking(uint256) external returns (uint256);
    function sync() external;
}

interface IUR {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

/// @notice TESTNET live trading helper: Universal Router V2.1.1, SETTLE -> SWAP -> TAKE.
///   forge script script/testnet/TradeProbe.s.sol --tc TradeProbe --sig "buy(address,uint256)" <hook> <quoteIn> ...
contract TradeProbe is Script {
    using Planner for Plan;

    address constant UR = 0x8876789976dEcBfCbBbe364623C63652db8C0904;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint8 constant CMD_V4_SWAP = 0x10;

    function buy(address hook, uint256 quoteIn) external {
        address q = IHookLite(hook).quote();
        address s = IHookLite(hook).synth();
        _swap(hook, q, s, quoteIn);
    }

    function sell(address hook, uint256 synthIn) external {
        address q = IHookLite(hook).quote();
        address s = IHookLite(hook).synth();
        _swap(hook, s, q, synthIn);
    }

    function backing(address hook, uint256 quoteIn) external {
        address q = IHookLite(hook).quote();
        vm.startBroadcast();
        IERC20(q).approve(hook, quoteIn);
        IHookLite(hook).addBacking(quoteIn);
        vm.stopBroadcast();
    }

    function _swap(address hook, address tokenIn, address tokenOut, uint256 amountIn) internal {
        (address a, address b) = IHookLite(hook).synth() < IHookLite(hook).quote()
            ? (IHookLite(hook).synth(), IHookLite(hook).quote())
            : (IHookLite(hook).quote(), IHookLite(hook).synth());
        bool zeroForOne = tokenIn == a;
        PoolKey memory key = PoolKey(Currency.wrap(a), Currency.wrap(b), 3000, 60, IHooks(hook));

        Plan memory plan = Planner.init();
        plan = plan.add(Actions.SETTLE, abi.encode(Currency.wrap(tokenIn), amountIn, true));
        plan = plan.add(
            Actions.SWAP_EXACT_IN_SINGLE,
            abi.encodePacked(
                bytes32(uint256(0x20)),
                abi.encode(
                    key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks,
                    zeroForOne, uint128(amountIn), uint128(0), uint256(0), bytes("")
                )
            )
        );
        plan = plan.add(Actions.TAKE_ALL, abi.encode(Currency.wrap(tokenOut), uint256(0)));

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = plan.encode();

        vm.startBroadcast();
        IERC20(tokenIn).approve(PERMIT2, type(uint256).max);
        IPermit2(PERMIT2).approve(tokenIn, UR, type(uint160).max, type(uint48).max);
        IUR(UR).execute(abi.encodePacked(CMD_V4_SWAP), inputs, block.timestamp + 300);
        vm.stopBroadcast();
    }
}
