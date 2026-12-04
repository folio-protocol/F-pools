// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FPoolsHarness} from "./utils/FPoolsHarness.sol";
import {FPoolsHandler} from "./handlers/FPoolsHandler.sol";

/// @notice Invariant pentest: random buys/sells/LP/oracle/donate/transfers must not break the book.
/// Run: forge test --match-contract FPoolsInvariant -vvv
contract FPoolsInvariantTest is FPoolsHarness {
    FPoolsHandler internal handler;

    function setUp() public {
        _deployLab();

        address[] memory actors = new address[](4);
        actors[0] = trader;
        actors[1] = lp;
        actors[2] = lp2;
        actors[3] = attacker;

        handler = new FPoolsHandler(hook, risk, synth, quoteToken, feed, swapRouter, poolKey, actors);
        targetContract(address(handler));
    }

    function invariant_claimNeverExceedsBacking() public view {
        assertLe(risk.traderClaim(hook.xTrader()), hook.yPool(), "claim > Y");
    }

    function invariant_identity() public view {
        uint256 y = hook.yPool();
        uint256 x = hook.xTrader();
        assertEq(risk.lpEquity(y, x) + risk.traderClaim(x), y, "Y != equity + claim");
    }

    /// @dev Shrunk fuzz sequence: a deep reverse split (k ~ 3e-14) then a forward split (k ~ 7e11).
    /// Scaling by `expWad(ln k)` as a WAD integer kept only k's five digits above 1e-18 and broke
    /// this by 8e-8 relative; the scaling is now taken in log space.
    function test_regression_deepCrashThenRunupKeepsBookInStep() public {
        handler.buy(170, 8726);
        handler.moveOracle(9844);
        handler.addBacking(
            13436073481302841335866880522907724790749987337675209607486459606345205732551,
            79002283619783521983550832952294143911073961529521
        );
        handler.moveOracle(2);
        handler.moveOracle(15792806971351906026801775);
        assertEq(synth.epoch(), 2, "expected a reverse then a forward split");
        invariant_xTraderExcludesInventory();
        // The one holder's balance matches X (rounding of a few wei at each split, magnified by the
        // later forward split, is all that separates them).
        assertApproxEqAbs(synth.balanceOf(lp2), hook.xTrader(), _splitTolerance(), "holder != X");
        assertBook();
    }

    function invariant_xTraderExcludesInventory() public view {
        uint256 inventory = synth.balanceOf(address(hook)) + synth.balanceOf(address(poolManager));
        assertApproxEqAbs(hook.xTrader() + inventory, synth.totalSupply(), _splitTolerance(), "inventory counted as claim");
    }

    function invariant_leverageMatchesCurve() public view {
        uint256 y = hook.yPool();
        uint256 x = hook.xTrader();
        uint256 L = risk.currentLeverage(y, x);
        assertLe(L, risk.maxLeverage());
        assertEq(L, risk.leverageFromEquities(risk.traderClaim(x), risk.lpEquity(y, x)));
    }

    function invariant_leverageBudgetSumsToMax() public view {
        uint256 y = hook.yPool();
        uint256 claim = risk.traderClaim(hook.xTrader());
        if (y == 0 || claim >= y) return;
        uint256 sum = risk.leverageAt(y, claim) + risk.shortLeverageAt(y, claim);
        assertApproxEqAbs(sum, risk.maxLeverage(), 2, "long + short leverage != Lmax");
    }

    function invariant_backingIsTrackedNotBalance() public view {
        assertGe(
            quoteToken.balanceOf(address(hook)),
            hook.backing() + hook.accruedProtocolFees(),
            "balance below tracked backing + fees"
        );
        assertEq(hook.yPool(), hook.backing() * hook.quoteScale());
    }

    function invariant_anchorMatchesBook() public view {
        (uint256 ax, uint256 ay) = risk.anchoredBook();
        assertEq(ax, hook.xTrader());
        assertEq(ay, hook.yPool());
    }

    function invariant_markIsAlwaysAPrice() public view {
        // Closed form: the mark never collapses to a 1 wei floor value from an oracle gap.
        uint256 mark = risk.lastTargetPrice();
        (,,,, bool paused) = lens.poolHealth(hook);
        assertEq(paused, mark < risk.minPrice());
    }
}

/// @notice Same invariants with the volatility-decay term on (sigma 60%) and time passing.
contract FPoolsInvariantDecayTest is FPoolsInvariantTest {
    function _sigmaRef() internal pure override returns (uint256) {
        return 0.6e18;
    }
}
