// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {StdUtils} from "forge-std/StdUtils.sol";
import {Vm} from "forge-std/Vm.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";

import {MockNvdaFeed} from "../mocks/MockNvdaFeed.sol";
import {FPoolsToken} from "../../src/FPoolsToken.sol";
import {FPoolsHook} from "../../src/FPoolsHook.sol";
import {RiskManager} from "../../src/RiskManager.sol";
import {FPoolsLens} from "../../src/FPoolsLens.sol";

/// @notice Bounded random actor against a live local FPools lab. Never reverts to the invariant runner.
contract FPoolsHandler is StdUtils {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 internal constant QUOTE_UNIT = 1e6;

    FPoolsHook public immutable hook;
    FPoolsLens internal immutable lens = new FPoolsLens();
    RiskManager public immutable risk;
    FPoolsToken public immutable synth;
    MockERC20 public immutable quote;
    MockNvdaFeed public immutable feed;
    IUniswapV4Router04 public immutable swapRouter;
    PoolKey public poolKey;

    address[] public actors;

    constructor(
        FPoolsHook hook_,
        RiskManager risk_,
        FPoolsToken synth_,
        MockERC20 quote_,
        MockNvdaFeed feed_,
        IUniswapV4Router04 swapRouter_,
        PoolKey memory poolKey_,
        address[] memory actors_
    ) {
        hook = hook_;
        risk = risk_;
        synth = synth_;
        quote = quote_;
        feed = feed_;
        swapRouter = swapRouter_;
        poolKey = poolKey_;
        for (uint256 i; i < actors_.length; ++i) {
            actors.push(actors_[i]);
        }
    }

    function buy(uint256 actorSeed, uint256 amount) external {
        address who = _actor(actorSeed);
        uint256 maxIn = quote.balanceOf(who);
        if (maxIn < QUOTE_UNIT) return;
        amount = bound(amount, QUOTE_UNIT, maxIn);
        if (lens.previewBuy(hook, amount) == 0) return;
        vm.prank(who);
        try swapRouter.swapExactTokensForTokens(
            amount, 0, _buyDirection(), poolKey, Constants.ZERO_BYTES, who, block.timestamp + 1
        ) {} catch {}
    }

    function sell(uint256 actorSeed, uint256 amount) external {
        address who = _actor(actorSeed);
        uint256 bal = synth.balanceOf(who);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        if (lens.previewSell(hook, amount) == 0) return;
        vm.prank(who);
        try swapRouter.swapExactTokensForTokens(
            amount, 0, !_buyDirection(), poolKey, Constants.ZERO_BYTES, who, block.timestamp + 1
        ) {} catch {}
    }

    function addBacking(uint256 actorSeed, uint256 amount) external {
        address who = _actor(actorSeed);
        uint256 maxIn = quote.balanceOf(who);
        if (maxIn < QUOTE_UNIT) return;
        amount = bound(amount, QUOTE_UNIT, maxIn);
        vm.prank(who);
        try hook.addBacking(amount) {} catch {}
    }

    function removeBacking(uint256 actorSeed, uint256 shares) external {
        address who = _actor(actorSeed);
        uint256 held = hook.sharesOf(who);
        if (held == 0) return;
        shares = bound(shares, 1, held);
        if (lens.previewRemoveBacking(hook, shares) == 0) return;
        vm.prank(who);
        try hook.removeBacking(shares) {} catch {}
    }

    function moveOracle(uint256 rawAnswer) external {
        int256 answer = int256(bound(rawAnswer, 5e8, 8_000e8));
        feed.set(answer);
        try hook.sync() {} catch {}
    }

    /// @dev Let time pass and keep the oracle fresh at its current price (decay accrues).
    function passTime(uint256 secondsPassed) external {
        vm.warp(block.timestamp + bound(secondsPassed, 1, 2 days));
        (, int256 answer,,,) = feed.latestRoundData();
        feed.set(answer);
    }

    function donate(uint256 actorSeed, uint256 amount) external {
        address who = _actor(actorSeed);
        uint256 maxIn = quote.balanceOf(who);
        if (maxIn < QUOTE_UNIT) return;
        amount = bound(amount, 1, maxIn);
        vm.prank(who);
        quote.transfer(address(hook), amount);
    }

    function transferSynth(uint256 fromSeed, uint256 toSeed, uint256 amount) external {
        address from = _actor(fromSeed);
        address to = _actor(toSeed);
        if (from == to) return;
        uint256 bal = synth.balanceOf(from);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        vm.prank(from);
        synth.transfer(to, amount);
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _buyDirection() internal view returns (bool) {
        return Currency.unwrap(poolKey.currency0) != address(synth);
    }
}
