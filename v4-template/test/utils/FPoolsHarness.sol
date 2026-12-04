// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {BaseTest} from "./BaseTest.sol";
import {MockNvdaFeed} from "../mocks/MockNvdaFeed.sol";
import {MockPausable} from "../mocks/MockPausable.sol";

import {FPoolsToken} from "../../src/FPoolsToken.sol";
import {OracleAdapter, IAggregatorV3} from "../../src/OracleAdapter.sol";
import {RiskManager} from "../../src/RiskManager.sol";
import {FPoolsHook} from "../../src/FPoolsHook.sol";
import {FPoolsHookFlags} from "../../src/FPoolsHookFlags.sol";
import {FPoolsProtocol} from "../../src/FPoolsProtocol.sol";
import {FPoolsLens} from "../../src/FPoolsLens.sol";
import {WadMath} from "../../src/WadMath.sol";

/// @notice Local FPools lab: 6-decimal quote (USDG-like), mock Chainlink, controllable actors.
/// Used by battle tests and the invariant pentest. Not a production deploy path.
abstract contract FPoolsHarness is BaseTest {
    uint256 internal constant WAD = 1e18;
    uint8 internal constant QUOTE_DECIMALS = 6;
    uint256 internal constant QUOTE_UNIT = 10 ** QUOTE_DECIMALS;
    uint256 internal constant MAX_STALENESS = 259200; // 3d, matches tsla.json

    FPoolsToken internal synth;
    OracleAdapter internal oracle;
    RiskManager internal risk;
    FPoolsHook internal hook;
    FPoolsProtocol internal protocolCfg;
    FPoolsLens internal lens;
    MockNvdaFeed internal feed;
    MockPausable internal pausable;
    MockERC20 internal quoteToken;

    Currency internal quoteCurrency;
    Currency internal synthCurrency;
    PoolKey internal poolKey;

    address internal trader = address(0xB0B);
    address internal lp = address(0xA11);
    address internal lp2 = address(0xA12);
    address internal attacker = address(0xBAD);

    /// @dev Default lab is zero-fee so exact-wei asserts hold. Fee suites override this.
    function _feeConfig() internal view virtual returns (FPoolsHook.FeeConfig memory) {
        return FPoolsHook.FeeConfig({
            swapFeeBps: 0,
            protocolFeeBps: 0,
            mintFeeBps: 0,
            redeemFeeBps: 0,
            bandLowBps: 0, bandHighBps: 0, maxSurchargeBps: 0,
            owner: address(this),
            protocol: address(protocolCfg),
            poolFee: 3000,
            tickSpacing: 60,
            ageFeeMilliBps: 0,
            maxAgeSurchargeBps: 0
        });
    }

    /// @dev Book leverage cap (WAD). 5x by default; re-strike suites use 500x.
    function _maxLeverage() internal view virtual returns (uint256) {
        return 5e18;
    }

    /// @dev Reference volatility for the decay term. 0 (off) keeps exact-wei asserts stable.
    function _sigmaRef() internal view virtual returns (uint256) {
        return 0;
    }

    /// @dev Protocol treasury for the lab. Fee suites override to watch a distinct address.
    function _treasury() internal view virtual returns (address) {
        return address(this);
    }

    function _deployLab() internal {
        deployArtifactsAndLabel();
        protocolCfg = new FPoolsProtocol(address(this), _treasury());
        lens = new FPoolsLens();

        synth = new FPoolsToken("TSx5", "TSx5");
        feed = new MockNvdaFeed();
        pausable = new MockPausable();
        oracle = new OracleAdapter(
            IAggregatorV3(address(feed)), MAX_STALENESS, address(pausable), IAggregatorV3(address(0)), 0
        );
        risk = new RiskManager(_maxLeverage(), oracle, _sigmaRef());
        quoteToken = new MockERC20("USDG", "USDG", QUOTE_DECIMALS);
        quoteCurrency = Currency.wrap(address(quoteToken));
        synthCurrency = Currency.wrap(address(synth));

        address flags = address(uint160(uint256(FPoolsHookFlags.permissionFlags()) ^ (0x5555 << 144)));
        bytes memory constructorArgs = abi.encode(poolManager, synth, oracle, risk, quoteToken, _feeConfig());
        deployCodeTo("FPoolsHook.sol:FPoolsHook", constructorArgs, flags);
        hook = FPoolsHook(flags);

        synth.setMinter(address(hook));
        risk.initialize(oracle.price(), oracle.price());
        risk.transferOwnership(address(hook));

        Currency c0 = Currency.unwrap(synthCurrency) < Currency.unwrap(quoteCurrency) ? synthCurrency : quoteCurrency;
        Currency c1 = Currency.unwrap(synthCurrency) < Currency.unwrap(quoteCurrency) ? quoteCurrency : synthCurrency;
        poolKey = PoolKey(c0, c1, 3000, 60, IHooks(hook));
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        quoteToken.mint(address(poolManager), 1_000_000 * QUOTE_UNIT);
        deal(address(synth), address(poolManager), 1_000_000e18, true);

        _fundQuote(lp, 1_000_000 * QUOTE_UNIT);
        _fundQuote(lp2, 1_000_000 * QUOTE_UNIT);
        _fundQuote(trader, 1_000_000 * QUOTE_UNIT);
        _fundQuote(attacker, 1_000_000 * QUOTE_UNIT);

        vm.prank(lp);
        hook.addBacking(20_000 * QUOTE_UNIT);

        vm.label(address(hook), "FPoolsHook");
        vm.label(address(synth), "Synth");
        vm.label(address(quoteToken), "Quote");
        vm.label(address(risk), "RiskManager");
        vm.label(address(oracle), "OracleAdapter");
        vm.label(address(feed), "MockFeed");
    }

    function _fundQuote(address who, uint256 amount) internal {
        quoteToken.mint(who, amount);
        vm.startPrank(who);
        quoteToken.approve(address(hook), type(uint256).max);
        quoteToken.approve(address(swapRouter), type(uint256).max);
        synth.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _buy(address who, uint256 quoteIn) internal {
        vm.prank(who);
        swapRouter.swapExactTokensForTokens({
            amountIn: quoteIn,
            amountOutMin: 0,
            zeroForOne: _buyDirection(),
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: who,
            deadline: block.timestamp + 1
        });
    }

    function _sell(address who, uint256 synthIn) internal {
        vm.prank(who);
        swapRouter.swapExactTokensForTokens({
            amountIn: synthIn,
            amountOutMin: 0,
            zeroForOne: _sellDirection(),
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: who,
            deadline: block.timestamp + 1
        });
    }

    function _buyDirection() internal view returns (bool) {
        return Currency.unwrap(poolKey.currency0) != address(synth);
    }

    function _sellDirection() internal view returns (bool) {
        return !_buyDirection();
    }

    function _setOracle(int256 answer) internal {
        feed.set(answer);
        hook.sync();
    }

    /// @dev y = LP equity + trader claim. Claim never exceeds backing. Inventory is not a claim.
    function assertBook() internal view {
        uint256 y = hook.yPool();
        uint256 x = hook.xTrader();
        uint256 claim = risk.traderClaim(x);
        uint256 eq = risk.lpEquity(y, x);
        assertLe(claim, y, "traderClaim > yPool");
        assertEq(eq + claim, y, "yPool != lpEquity + traderClaim");
        uint256 inventory = synth.balanceOf(address(hook)) + synth.balanceOf(address(poolManager));
        if (synth.epoch() == 0) {
            assertEq(x + inventory, synth.totalSupply(), "xTrader + inventory != totalSupply");
        } else {
            uint256 supply = synth.totalSupply();
            assertApproxEqAbs(x + inventory, supply, _splitTolerance(), "xTrader + inventory !~ totalSupply");
        }
        assertGe(
            quoteToken.balanceOf(address(hook)),
            hook.backing() + hook.accruedProtocolFees(),
            "hook balance below tracked backing + fees"
        );
        (uint256 ax, uint256 ay) = risk.anchoredBook();
        assertEq(ax, x, "anchor X drifted from the tracked book");
        assertEq(ay, y, "anchor Y drifted from the tracked backing");
    }

    /// @dev How far `X_trader + inventory` may sit from `totalSupply` after splits. X is rescaled
    /// once per split and balances convert in one step, all in log space: ~1e-18 relative, plus a
    /// few wei of integer rounding at each split, which every later split then multiplies by its
    /// factor (a wei rounded during a deep crash is many wei after a run-up; its value is the same).
    /// After a split, a sell may also clear up to `X_DUST` of leftover `X`.
    function _splitTolerance() internal view returns (uint256 tol) {
        uint256 e = synth.epoch();
        if (e == 0) return 0;
        int256 now_ = synth.cumLnScale(e);
        tol = e * (synth.totalSupply() / 1e16) + hook.X_DUST();
        for (uint256 i = 1; i <= e; ++i) {
            int256 growth = now_ - synth.cumLnScale(i);
            tol += growth > 0 ? 16 * uint256(WadMath.expWad(growth)) / 1e18 + 16 : 16;
        }
    }
}
