// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {FPoolsHook} from "./FPoolsHook.sol";
import {FPoolsFactory} from "./FPoolsFactory.sol";
import {RiskManager} from "./RiskManager.sol";

/// @notice Stateless read layer for FPools markets: previews, health snapshots, and registry
/// aggregates. Nothing here is needed to trade or provide backing, so it lives outside the hook
/// (smaller hook, cheaper deploys). Anyone can deploy their own; it holds no state or authority.
contract FPoolsLens {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;

    struct Fees {
        uint256 swapFeeBps;
        uint256 protocolFeeBps;
        uint256 mintFeeBps;
        uint256 redeemFeeBps;
        uint256 bandLowBps;
        uint256 bandHighBps;
        uint256 maxSurchargeBps;
    }

    struct Snapshot {
        address hook;
        address synth;
        address owner;
        uint256 mark; // synth price, WAD
        uint256 oraclePrice; // live oracle price; 0 if the oracle cannot answer right now
        bool oracleLive;
        bool dormant; // mark below the buy floor
        uint256 backingWad; // Y
        uint256 claimWad; // T
        uint256 lpEquityWad; // Y - T
        uint256 longShareBps; // T / Y
        uint256 longLeverage; // WAD
        uint256 lpLeverage; // WAD
        uint256 maxLeverage; // WAD
        uint256 xTrader; // synth held by traders, WAD
        uint256 totalShares;
        uint256 sharePriceWad; // LP equity per share
        uint256 accruedProtocolFees; // native quote units
        Fees fees;
    }

    struct Account {
        uint256 synthBalance;
        uint256 synthValueWad;
        uint256 shares;
        uint256 lpValueWad;
    }

    // ─── registry ───────────────────────────────────────────────────

    /// @return treasury Where every market's protocol fees go.
    /// @return creationEnabled Whether anyone can currently create a market.
    /// @return poolCount Number of markets in the registry.
    function protocolOverview(FPoolsFactory factory)
        external
        view
        returns (address treasury, bool creationEnabled, uint256 poolCount)
    {
        return (factory.treasury(), factory.creationEnabled(), factory.poolCount());
    }

    function snapshots(FPoolsFactory factory, uint256 offset, uint256 limit)
        external
        view
        returns (Snapshot[] memory out)
    {
        uint256 total = factory.poolCount();
        if (offset >= total) return out;
        uint256 n = total - offset;
        if (n > limit) n = limit;
        out = new Snapshot[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = snapshot(FPoolsHook(factory.hookAt(offset + i)));
        }
    }

    /// @notice Protocol fees waiting to be collected across `limit` markets from `offset`
    /// (native quote units per market, summed; all markets of one factory share a quote token).
    function pendingProtocolFees(FPoolsFactory factory, uint256 offset, uint256 limit)
        external
        view
        returns (uint256 total)
    {
        uint256 count = factory.poolCount();
        uint256 end = offset + limit > count ? count : offset + limit;
        for (uint256 i = offset; i < end; ++i) {
            total += FPoolsHook(factory.hookAt(i)).accruedProtocolFees();
        }
    }

    // ─── one market ─────────────────────────────────────────────────

    function snapshot(FPoolsHook hook) public view returns (Snapshot memory s) {
        RiskManager risk = hook.risk();
        s.hook = address(hook);
        s.synth = address(hook.synth());
        s.owner = hook.owner();
        s.mark = risk.markPrice();
        try hook.oracle().price() returns (uint256 p) {
            s.oraclePrice = p;
            s.oracleLive = p != 0;
        } catch {}
        s.dormant = s.mark < risk.minPrice();
        s.backingWad = hook.yPool();
        s.xTrader = hook.xTrader();
        s.claimWad = FullMath.mulDiv(s.xTrader, s.mark, WAD);
        s.lpEquityWad = s.claimWad >= s.backingWad ? 0 : s.backingWad - s.claimWad;
        s.longShareBps = s.backingWad == 0 ? 0 : FullMath.mulDiv(s.claimWad, BPS, s.backingWad);
        s.longLeverage = risk.leverageAt(s.backingWad, s.claimWad);
        s.lpLeverage = risk.shortLeverageAt(s.backingWad, s.claimWad);
        s.maxLeverage = risk.maxLeverage();
        s.totalShares = hook.totalShares();
        s.sharePriceWad = s.totalShares == 0 ? 0 : FullMath.mulDiv(s.lpEquityWad, WAD, s.totalShares);
        s.accruedProtocolFees = hook.accruedProtocolFees();
        s.fees = Fees(
            hook.swapFeeBps(),
            hook.protocolFeeBps(),
            hook.mintFeeBps(),
            hook.redeemFeeBps(),
            hook.bandLowBps(),
            hook.bandHighBps(),
            hook.maxSurchargeBps()
        );
    }

    function account(FPoolsHook hook, address user) external view returns (Account memory a) {
        uint256 mark = hook.risk().markPrice();
        a.synthBalance = IERC20(address(hook.synth())).balanceOf(user);
        a.synthValueWad = FullMath.mulDiv(a.synthBalance, mark, WAD);
        a.shares = hook.sharesOf(user);
        uint256 ts = hook.totalShares();
        if (ts != 0 && a.shares != 0) {
            Snapshot memory s = snapshot(hook);
            a.lpValueWad = FullMath.mulDiv(a.shares, s.lpEquityWad, ts);
        }
    }

    /// @notice Health at a glance: mark, long leverage, LP equity, trader claim, and whether the
    /// market is dormant.
    function poolHealth(FPoolsHook hook)
        external
        view
        returns (uint256 price, uint256 lev, uint256 lpEq, uint256 claim, bool dormant)
    {
        Snapshot memory s = snapshot(hook);
        return (s.mark, s.longLeverage, s.lpEquityWad, s.claimWad, s.dormant);
    }

    /// @notice Fee (BPS) an action of `notionalNative` (quote native units) would pay right now,
    /// including the band surcharge. `kind`: 0 buy, 1 sell, 2 LP add, 3 LP exit.
    function feeBps(FPoolsHook hook, uint8 kind, uint256 notionalNative) external view returns (uint256) {
        return hook.feeBps(kind, notionalNative * hook.quoteScale());
    }

    // ─── previews (mirror the hook's fills) ─────────────────────────

    function previewBuy(FPoolsHook hook, uint256 quoteIn) public view returns (uint256 synthOut) {
        uint256 mark = hook.risk().markPrice();
        uint256 scale = hook.quoteScale();
        uint256 fee = FullMath.mulDivRoundingUp(quoteIn, hook.feeBps(0, quoteIn * scale), BPS);
        synthOut = FullMath.mulDiv((quoteIn - fee) * scale, WAD, mark);
    }

    function previewSell(FPoolsHook hook, uint256 synthIn) external view returns (uint256 quoteOut) {
        uint256 mark = hook.risk().markPrice();
        uint256 scale = hook.quoteScale();
        uint256 quoteWad = FullMath.mulDiv(synthIn, mark, WAD);
        uint256 gross = quoteWad / scale;
        uint256 fee = FullMath.mulDivRoundingUp(gross, hook.feeBps(1, quoteWad), BPS);
        quoteOut = gross - fee;
    }

    /// @notice A buy's output and where it leaves the long share `T / Y`, plus the fee paid.
    function previewBuyImpact(FPoolsHook hook, uint256 quoteIn)
        external
        view
        returns (uint256 synthOut, uint256 longShareAfterBps, uint256 feeBpsPaid)
    {
        uint256 scale = hook.quoteScale();
        feeBpsPaid = hook.feeBps(0, quoteIn * scale);
        synthOut = previewBuy(hook, quoteIn);
        uint256 claimAfter = FullMath.mulDiv(hook.xTrader() + synthOut, hook.risk().markPrice(), WAD);
        uint256 yAfter = hook.yPool() + (quoteIn * scale) - (FullMath.mulDivRoundingUp(quoteIn, feeBpsPaid, BPS) * scale);
        longShareAfterBps = yAfter == 0 ? 0 : FullMath.mulDiv(claimAfter, BPS, yAfter);
    }

    /// @notice Shares and pool fraction an LP gets for `quoteIn`. Mirrors addBacking.
    function previewAddBacking(FPoolsHook hook, uint256 quoteIn)
        external
        view
        returns (uint256 sharesOut, uint256 shareOfPoolBps)
    {
        uint256 scale = hook.quoteScale();
        uint256 total = hook.totalShares();
        Snapshot memory s = snapshot(hook);
        uint256 eq = s.lpEquityWad;
        bool genesis = total == 0 || eq == 0;
        uint256 fee = genesis ? 0 : FullMath.mulDivRoundingUp(quoteIn, hook.mintFeeBps(), BPS);
        uint256 extra = genesis ? 0 : FullMath.mulDivRoundingUp(quoteIn, hook.feeBps(2, quoteIn * scale), BPS);
        uint256 netWad = (quoteIn - fee - extra) * scale;
        if (genesis) {
            sharesOut = netWad;
            shareOfPoolBps = BPS;
        } else {
            sharesOut = FullMath.mulDiv(netWad, total, eq);
            shareOfPoolBps = FullMath.mulDiv(sharesOut, BPS, total + sharesOut);
        }
    }

    /// @notice Quote an LP receives for burning `shares`, net of the redeem fee and surcharge.
    function previewRemoveBacking(FPoolsHook hook, uint256 shares) external view returns (uint256 quoteOut) {
        uint256 total = hook.totalShares();
        if (shares == 0 || total == 0) return 0;
        uint256 scale = hook.quoteScale();
        uint256 gross = FullMath.mulDiv(shares, snapshot(hook).lpEquityWad, total) / scale;
        uint256 fee = FullMath.mulDivRoundingUp(gross, hook.feeBps(3, gross * scale), BPS);
        quoteOut = gross - fee;
    }
}
