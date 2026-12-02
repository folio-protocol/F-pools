// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {Plan, Planner} from "@uniswap/v4-periphery/test/shared/Planner.sol";

import {FPoolsHook} from "../src/FPoolsHook.sol";
import {RiskManager} from "../src/RiskManager.sol";
import {IOracle} from "../src/IOracle.sol";
import {IAggregatorV3} from "../src/OracleAdapter.sol";

interface IRiskV1 {
    function leverage() external view returns (uint256);
}

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

/// @notice Thin live-fork suite against canonical TSLAx5. Does not mock the real feed.
/// Requires ROBINHOOD_RPC_URL. Skips cleanly when unset.
///
///   forge test --match-contract FPoolsLiveFork -vvv
contract FPoolsLiveForkTest is Test {
    using Planner for Plan;

    address constant HOOK = 0xd8b4e3F317A755bC9CBEDb9D68D8069B24d11688;
    address constant SYNTH = 0x5B9c89050017be582400Eb0faC0a61c3Bc887930;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant UR = 0x8876789976dEcBfCbBbe364623C63652db8C0904;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant FEED = 0x4A1166a659A55625345e9515b32adECea5547C38;
    uint8 constant CMD_V4_SWAP = 0x10;

    FPoolsHook internal hook;
    RiskManager internal risk;
    IOracle internal liveOracle;
    PoolKey internal poolKey;
    bool internal forked;
    address internal actor = address(0xBEEF);

    function setUp() public {
        try vm.envString("ROBINHOOD_RPC_URL") returns (string memory url) {
            if (bytes(url).length == 0) return;
            vm.createSelectFork(url);
            forked = true;
        } catch {
            return;
        }

        hook = FPoolsHook(HOOK);
        risk = hook.risk();
        liveOracle = hook.oracle();
        poolKey = _sortedKey();
        vm.label(HOOK, "TSLAx5Hook");
        vm.label(SYNTH, "TSLAx5");
        vm.label(USDG, "USDG");
    }

    modifier onFork() {
        if (!forked) {
            vm.skip(true, "ROBINHOOD_RPC_URL not set");
        }
        _;
    }

    function test_liveIdentity() public onFork {
        uint256 y = hook.yPool();
        uint256 x = hook.xTrader();
        uint256 claim = risk.traderClaim(x);
        uint256 eq = risk.lpEquity(y, x);
        console2.log("yPool", y);
        console2.log("xTrader", x);
        console2.log("claim", claim);
        console2.log("lpEquity", eq);
        console2.log("P", risk.lastTargetPrice());
        console2.log("L", IRiskV1(address(risk)).leverage());
        assertLe(claim, y, "live claim > Y");
        assertEq(eq + claim, y, "live identity");
        uint256 inventory = IERC20(SYNTH).balanceOf(HOOK) + IERC20(SYNTH).balanceOf(address(hook.poolManager()));
        assertEq(x + inventory, IERC20(SYNTH).totalSupply(), "live xTrader");
    }

    function test_liveUnsyncedFeedIsExplicit() public onFork {
        uint256 adapter = liveOracle.price();
        uint256 last = risk.lastOraclePrice();
        console2.log("adapter", adapter);
        console2.log("lastOracle", last);
        if (adapter == last) {
            uint256 p = risk.lastTargetPrice();
            hook.sync();
            assertEq(risk.lastTargetPrice(), p, "heartbeat recompounded");
            assertEq(risk.lastOraclePrice(), last);
        }
    }

    function test_liveFeedRoundIsReadable() public onFork {
        (uint80 roundId, int256 answer,, uint256 updatedAt,) = IAggregatorV3(FEED).latestRoundData();
        console2.log("roundId", roundId);
        console2.log("answer", uint256(answer));
        console2.log("age", block.timestamp - updatedAt);
        assertTrue(answer > 0);
    }

    function test_liveSmoke_addBuySellRemove() public onFork {
        uint256 quoteIn = 2e6;
        deal(USDG, actor, 20e6);

        vm.startPrank(actor);
        IERC20(USDG).approve(HOOK, type(uint256).max);
        hook.addBacking(10e6);

        IERC20(USDG).approve(PERMIT2, type(uint256).max);
        IPermit2(PERMIT2).approve(USDG, UR, type(uint160).max, type(uint48).max);
        IERC20(SYNTH).approve(PERMIT2, type(uint256).max);
        IPermit2(PERMIT2).approve(SYNTH, UR, type(uint160).max, type(uint48).max);
        vm.stopPrank();

        uint256 yBefore = hook.yPool();
        _urSwap(quoteIn, true);
        uint256 synthBal = IERC20(SYNTH).balanceOf(actor);
        assertGt(synthBal, 0, "buy minted nothing");
        assertGt(hook.yPool(), yBefore, "buy did not increase Y");

        _urSwap(synthBal, false);
        assertEq(IERC20(SYNTH).balanceOf(actor), 0, "sell leftover");

        uint256 shares = hook.lpShares(actor);
        vm.prank(actor);
        uint256 out = hook.removeBacking(shares);
        assertGt(out, 0);
        assertEq(hook.lpShares(actor), 0);
    }

    function _sortedKey() internal pure returns (PoolKey memory key) {
        (Currency c0, Currency c1) = SYNTH < USDG
            ? (Currency.wrap(SYNTH), Currency.wrap(USDG))
            : (Currency.wrap(USDG), Currency.wrap(SYNTH));
        key = PoolKey({currency0: c0, currency1: c1, fee: 3000, tickSpacing: 60, hooks: IHooks(HOOK)});
    }

    function _urSwap(uint256 amountIn, bool buy) internal {
        bool zeroForOne = buy
            ? Currency.unwrap(poolKey.currency0) == USDG
            : Currency.unwrap(poolKey.currency0) == SYNTH;
        Currency inCur = buy ? Currency.wrap(USDG) : Currency.wrap(SYNTH);
        Currency outCur = buy ? Currency.wrap(SYNTH) : Currency.wrap(USDG);

        Plan memory plan = Planner.init();
        plan = plan.add(Actions.SETTLE, abi.encode(inCur, amountIn, true));
        plan = plan.add(Actions.SWAP_EXACT_IN_SINGLE, _encodeV211(uint128(amountIn), zeroForOne));
        plan = plan.add(Actions.TAKE_ALL, abi.encode(outCur, uint256(0)));

        bytes memory commands = abi.encodePacked(CMD_V4_SWAP);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = plan.encode();

        vm.prank(actor);
        IUniversalRouter(UR).execute(commands, inputs, block.timestamp + 600);
    }

    function _encodeV211(uint128 amountIn, bool zeroForOne) internal view returns (bytes memory) {
        bytes memory structBody = abi.encode(
            poolKey.currency0,
            poolKey.currency1,
            poolKey.fee,
            poolKey.tickSpacing,
            poolKey.hooks,
            zeroForOne,
            amountIn,
            uint128(0),
            uint256(0),
            bytes("")
        );
        return abi.encodePacked(bytes32(uint256(0x20)), structBody);
    }
}
