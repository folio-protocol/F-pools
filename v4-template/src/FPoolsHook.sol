// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "uniswap-hooks/src/base/BaseHook.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager, SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";

import {FPoolsToken} from "./FPoolsToken.sol";
import {IOracle} from "./IOracle.sol";
import {RiskManager} from "./RiskManager.sol";
import {FPoolsHookFlags} from "./FPoolsHookFlags.sol";
import {TransientReentrancyGuard} from "./TransientReentrancyGuard.sol";
import {IFPoolsProtocolConfig} from "./FPoolsProtocol.sol";

/// @notice Interface to read decimals from the quote token (USDG, USDC, etc.)
/// @notice Optional oracle extension: time of the last verified observation (seconds).
interface IOracleAge {
    function lastObservationsTimestamp() external view returns (uint32);
}

interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

/// @notice Uniswap v4 hook: leveraged synthetic market with oracle-priced execution.
///
/// Uses beforeSwapReturnDelta to replace the CLAMM with oracle-priced fills at P_target.
/// The hook holds quote-token backing from LPs (CustomCurveHook pattern).
/// Synthetic tokens are minted/burned on demand by the hook.
/// Traders swap through the standard v4 router.
///
/// Decimal handling: the hook reads decimals() from the quote token at construction
/// and normalizes all internal math to WAD (1e18). Transfer amounts use native decimals.
/// The synthetic token is always 18 decimals.
///
/// Architecture:
///   Oracle → IOracle (Chainlink or v3 TWAP) → RiskManager (P_target, leverage, solvency)
///   ↕
///   FPoolsHook (custom curve, LP backing, inventory mint/burn)
///   ↕
///   PoolManager (swap routing, delta accounting)
///   ↕
///   Traders via v4 router
contract FPoolsHook is BaseHook, Ownable, TransientReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using SafeERC20 for IERC20;
    using TransientStateLibrary for IPoolManager;

    uint256 public constant WAD = 1e18;
    uint256 public constant BPS = 10_000;
    /// @notice Cap on swap / mint / redeem fee rates: 10%.
    uint256 public constant MAX_FEE_BPS = 1_000;
    /// @notice After a re-strike, a sell that leaves `X_trader` at or below this (1e-9 tokens)
    /// clears it: that is split rounding, not a position, and clearing it lets the book re-peg.
    uint256 public constant X_DUST = 1e9;

    error UnconfiguredPool();
    error ZeroAmount();
    error InsufficientBacking();
    error InsufficientShares();
    error AddLiquidityDirectToHook();
    error FeeTooHigh();
    error TreasuryRequired();
    error NothingToCollect();
    error UnsupportedQuoteDecimals();
    error AmountTooLarge();
    error Slippage();
    error UnexpectedTransferAmount();
    error PoolAlreadyConfigured();
    error InvalidPoolKey();
    error OracleMismatch();
    error InvalidBand();

    /// @notice Immutable fee rates + owner + protocol address, fixed at deploy.
    /// Rates cannot change after deploy; a different fee schedule is a new market.
    struct FeeConfig {
        uint16 swapFeeBps; // taken from the quote notional of every buy/sell
        uint16 protocolFeeBps; // share of the swap fee routed to the protocol (of BPS)
        uint16 mintFeeBps; // addBacking fee, accrues to the protocol treasury
        uint16 redeemFeeBps; // removeBacking fee, stays in Y (last LP: to protocol)
        uint16 bandLowBps; // target band floor for T/Y (BPS of Y)
        uint16 bandHighBps; // target band ceiling for T/Y (BPS of Y)
        uint16 maxSurchargeBps; // extra fee at the far edge of the range; 0 = dynamic fees off
        address owner; // hook owner (the deployer)
        address protocol; // FPoolsProtocol (the factory) that supplies the live treasury
        uint24 poolFee; // v4 PoolKey.fee this hook will ever serve
        int24 tickSpacing; // v4 PoolKey.tickSpacing this hook will ever serve
        uint32 ageFeeMilliBps; // stale-quote fee: milli-bps per 1x leverage per sqrt(second) of oracle age; 0 = off
        uint16 maxAgeSurchargeBps; // cap on the stale-quote surcharge
    }

    FPoolsToken public immutable synth;
    IOracle public immutable oracle;
    RiskManager public immutable risk;
    IERC20 public immutable quote;

    /// @notice Scale factor to normalize quote token to WAD: 10^(18 - quoteDecimals).
    /// For 18-decimal tokens: quoteScale = 1. For 6-decimal USDG: quoteScale = 1e12.
    uint256 public immutable quoteScale;

    // Immutable fee rates (see FeeConfig). All zero = V1 zero-fee behavior.
    uint16 public immutable swapFeeBps;
    uint16 public immutable protocolFeeBps;
    uint16 public immutable mintFeeBps;
    uint16 public immutable redeemFeeBps;
    /// @notice Target band for the long share `s = T / Y` (BPS). Actions that would leave `s`
    /// outside it, further out than it already is, pay a surcharge that ramps linearly from 0
    /// at the band edge to `maxSurchargeBps` at `s = 0` (below) or `s = 100%` (above).
    uint16 public immutable bandLowBps;
    uint16 public immutable bandHighBps;
    uint16 public immutable maxSurchargeBps;
    /// @notice Protocol contract (the factory) that holds the treasury every market pays.
    uint32 public immutable ageFeeMilliBps;
    uint16 public immutable maxAgeSurchargeBps;

    address public immutable protocol;
    /// @notice Only this v4 fee/tickSpacing pair may initialize (with synth+quote).
    uint24 public immutable poolFee;
    int24 public immutable tickSpacing;

    PoolId public poolId;
    bool public poolConfigured;

    // LP share accounting (shares are WAD-scaled). `shareEpoch` invalidates
    // leftover balances after a zero-equity recap so wiped LPs cannot claim new capital.
    mapping(address => uint256) public lpShares;
    mapping(address => uint256) public lpShareEpoch;
    uint256 public totalShares;
    uint256 public shareEpoch;

    /// @notice Protocol fees accrued but not yet collected, in NATIVE quote decimals.
    /// Excluded from yPool() so protocol revenue never counts as LP backing.
    uint256 public accruedProtocolFees;

    /// @notice LP backing `Y` in NATIVE quote decimals, tracked from fills and backing changes.
    /// A plain ERC-20 transfer to the hook cannot be refused, so `balanceOf` is not trusted:
    /// anything above `backing + accruedProtocolFees` is excess, swept by the owner.
    uint256 public backing;

    /// @dev Oracle price and the mark it produced, read once per entry point.
    struct MarkCtx {
        uint256 pOracle;
        uint256 price;
    }

    event Bought(address indexed trader, uint256 quoteIn, uint256 synthOut);
    event Sold(address indexed trader, uint256 synthIn, uint256 quoteOut);
    event BackingAdded(address indexed lp, uint256 quoteIn, uint256 shares);
    event BackingRemoved(address indexed lp, uint256 shares, uint256 quoteOut);
    event ShareEpochAdvanced(uint256 epoch);
    event ProtocolFeesCollected(address indexed treasury, uint256 amount);
    event ExcessSwept(address indexed to, uint256 amount);

    constructor(
        IPoolManager _poolManager,
        FPoolsToken synth_,
        IOracle oracle_,
        RiskManager risk_,
        IERC20 quote_,
        FeeConfig memory feeCfg
    ) BaseHook(_poolManager) Ownable(feeCfg.owner) {
        if (address(risk_.oracle()) != address(oracle_)) revert OracleMismatch();
        synth = synth_;
        oracle = oracle_;
        risk = risk_;
        quote = quote_;
        uint8 dec = IERC20Decimals(address(quote_)).decimals();
        if (dec > 18) revert UnsupportedQuoteDecimals();
        quoteScale = 10 ** (18 - dec);

        if (
            feeCfg.swapFeeBps > MAX_FEE_BPS || feeCfg.mintFeeBps > MAX_FEE_BPS
                || feeCfg.redeemFeeBps > MAX_FEE_BPS || feeCfg.protocolFeeBps > BPS
            || uint256(feeCfg.swapFeeBps) + feeCfg.maxSurchargeBps + feeCfg.maxAgeSurchargeBps > MAX_FEE_BPS
                || uint256(feeCfg.mintFeeBps) + feeCfg.maxSurchargeBps + feeCfg.maxAgeSurchargeBps > MAX_FEE_BPS
                || uint256(feeCfg.redeemFeeBps) + feeCfg.maxSurchargeBps + feeCfg.maxAgeSurchargeBps > MAX_FEE_BPS
        ) revert FeeTooHigh();
        if (feeCfg.maxSurchargeBps > 0 && (feeCfg.bandLowBps >= feeCfg.bandHighBps || feeCfg.bandHighBps > BPS)) {
            revert InvalidBand();
        }
        // Any path that can accrue protocol revenue needs a treasury from day one.
        bool protocolCanEarn = (feeCfg.swapFeeBps > 0 && feeCfg.protocolFeeBps > 0)
            || feeCfg.mintFeeBps > 0 || feeCfg.redeemFeeBps > 0;
        if (protocolCanEarn && feeCfg.protocol == address(0)) revert TreasuryRequired();

        swapFeeBps = feeCfg.swapFeeBps;
        protocolFeeBps = feeCfg.protocolFeeBps;
        mintFeeBps = feeCfg.mintFeeBps;
        redeemFeeBps = feeCfg.redeemFeeBps;
        bandLowBps = feeCfg.bandLowBps;
        bandHighBps = feeCfg.bandHighBps;
        maxSurchargeBps = feeCfg.maxSurchargeBps;
        ageFeeMilliBps = feeCfg.ageFeeMilliBps;
        maxAgeSurchargeBps = feeCfg.maxAgeSurchargeBps;
        protocol = feeCfg.protocol;
        if (feeCfg.tickSpacing == 0) revert InvalidPoolKey();
        poolFee = feeCfg.poolFee;
        tickSpacing = feeCfg.tickSpacing;
    }

    // ─── v4 permissions ─────────────────────────────────────────────

    /// @notice Address bits for CREATE2 mining. Must stay in sync with `getHookPermissions()`.
    function permissionFlags() public pure returns (uint160) {
        return FPoolsHookFlags.permissionFlags();
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ─── v4 lifecycle hooks ─────────────────────────────────────────

    function _beforeInitialize(address, PoolKey calldata key, uint160) internal override returns (bytes4) {
        if (poolConfigured) revert PoolAlreadyConfigured();
        _assertCanonicalKey(key);
        poolId = key.toId();
        poolConfigured = true;
        return BaseHook.beforeInitialize.selector;
    }

    /// @notice Reject direct v4 liquidity adds. LPs deposit through addBacking(). Direct removes
    /// cannot exist: no v4 position can ever be created on this pool.
    function _beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert AddLiquidityDirectToHook();
    }

    /// @notice Core: replace CLAMM with oracle-priced execution.
    function _beforeSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData
    ) internal override nonReentrant returns (bytes4, BeforeSwapDelta, uint24) {
        _requirePool(key);
        MarkCtx memory ctx = _markCtx();

        bool isBuy = _isBuySynth(key, params);
        if (isBuy) {
            risk.assertBuyAllowed(ctx.price);
        }

        BeforeSwapDelta hookDelta = _executeSwap(key, params, isBuy, hookData, ctx);
        return (BaseHook.beforeSwap.selector, hookDelta, 0);
    }

    /// @notice Execute a swap at the oracle-derived mark.
    /// All price math in WAD. Transfer amounts in native token decimals.
    function _executeSwap(
        PoolKey calldata key,
        SwapParams calldata params,
        bool isBuy,
        bytes calldata hookData,
        MarkCtx memory ctx
    ) internal returns (BeforeSwapDelta) {
        if (params.amountSpecified == type(int256).min) revert AmountTooLarge();

        bool isExactInput = params.amountSpecified < 0;
        uint256 specifiedAbs =
            isExactInput ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);

        (uint256 amountIn, uint256 amountOut) = isBuy
            ? _fillBuy(key, params, specifiedAbs, isExactInput, ctx)
            : _fillSell(key, params, specifiedAbs, isExactInput, ctx);

        _assertFitsInt128(specifiedAbs);
        _assertFitsInt128(amountIn);
        _assertFitsInt128(amountOut);
        if (isExactInput) _assertMinOut(hookData, amountOut);

        int128 deltaUnspecified =
            isExactInput ? -int128(int256(amountOut)) : int128(int256(amountIn));
        return toBeforeSwapDelta(int128(-params.amountSpecified), deltaUnspecified);
    }

    function _fillBuy(
        PoolKey calldata key,
        SwapParams calldata params,
        uint256 specifiedAbs,
        bool isExactInput,
        MarkCtx memory ctx
    ) internal returns (uint256 amountIn, uint256 amountOut) {
        (Currency inputCurrency, Currency outputCurrency) = _getInputOutput(key, params);

        uint256 feeQuote;
        uint256 netQuoteWad;
        if (isExactInput) {
            amountIn = specifiedAbs;
            feeQuote = FullMath.mulDivRoundingUp(
                specifiedAbs, _feeBps(0, swapFeeBps, ctx.price, specifiedAbs * quoteScale), BPS
            );
            netQuoteWad = (specifiedAbs - feeQuote) * quoteScale;
            amountOut = FullMath.mulDiv(netQuoteWad, WAD, ctx.price);
        } else {
            amountOut = specifiedAbs;
            netQuoteWad = FullMath.mulDivRoundingUp(specifiedAbs, ctx.price, WAD);
            uint256 netQuote = (netQuoteWad + quoteScale - 1) / quoteScale;
            amountIn = FullMath.mulDivRoundingUp(netQuote, BPS, BPS - _feeBps(0, swapFeeBps, ctx.price, netQuoteWad));
            feeQuote = amountIn - netQuote;
        }
        if (amountOut == 0 || amountIn == 0) revert ZeroAmount();
        backing += amountIn - _accrueSwapFee(feeQuote);
        _reanchor(ctx.pOracle, xTrader() + amountOut);

        poolManager.take(inputCurrency, address(this), amountIn);
        synth.mint(address(this), amountOut);
        _settleCurrency(outputCurrency, amountOut);
    }

    function _fillSell(
        PoolKey calldata key,
        SwapParams calldata params,
        uint256 specifiedAbs,
        bool isExactInput,
        MarkCtx memory ctx
    ) internal returns (uint256 amountIn, uint256 amountOut) {
        (Currency inputCurrency, Currency outputCurrency) = _getInputOutput(key, params);

        uint256 feeQuote;
        if (isExactInput) {
            amountIn = specifiedAbs;
            uint256 quoteWad = FullMath.mulDiv(specifiedAbs, ctx.price, WAD);
            if (quoteWad > yPool()) revert InsufficientBacking();
            uint256 grossQuote = quoteWad / quoteScale;
            feeQuote = FullMath.mulDivRoundingUp(grossQuote, _feeBps(1, swapFeeBps, ctx.price, quoteWad), BPS);
            amountOut = grossQuote - feeQuote;
        } else {
            amountOut = specifiedAbs;
            uint256 grossQuote = _grossForSellOut(ctx.price, specifiedAbs);
            feeQuote = grossQuote - specifiedAbs;
            uint256 quoteWad = grossQuote * quoteScale;
            if (quoteWad > yPool()) revert InsufficientBacking();
            amountIn = FullMath.mulDivRoundingUp(quoteWad, WAD, ctx.price);
        }
        if (amountOut == 0 || amountIn == 0) revert ZeroAmount();
        backing -= amountOut + _accrueSwapFee(feeQuote);
        // After a re-strike, `X` and the lazily converted balances agree only to rounding: floor
        // at 0, and clear what is left once it is dust, so the last seller empties the book.
        uint256 x = xTrader();
        uint256 left = amountIn >= x ? 0 : x - amountIn;
        if (left <= X_DUST && synth.epoch() != 0) left = 0;
        _reanchor(ctx.pOracle, left);

        poolManager.take(inputCurrency, address(this), amountIn);
        synth.burn(address(this), amountIn);
        _settleCurrency(outputCurrency, amountOut);
    }

 
    /// @param quoteIn Amount of quote token in native decimals.
    /// Mint fee comes off quoteIn and accrues to the protocol treasury.
    /// Waived when `totalShares == 0` or LP equity is 0 (genesis / post-wipe recap).
    function addBacking(uint256 quoteIn) external nonReentrant returns (uint256 shares) {
        if (quoteIn == 0) revert ZeroAmount();
        MarkCtx memory ctx = _markCtx();

        uint256 eq = _lpEquityAt(ctx.price);
        bool genesis = totalShares == 0 || eq == 0;
        if (eq == 0 && totalShares != 0) {
            _advanceShareEpoch();
        }
        uint256 fee = genesis ? 0 : FullMath.mulDivRoundingUp(quoteIn, mintFeeBps, BPS);
        // Band surcharge stays in Y for existing LPs (the payer gets no shares for it).
        uint256 extra = genesis ? 0 : FullMath.mulDivRoundingUp(quoteIn, _feeBps(2, 0, ctx.price, quoteIn * quoteScale), BPS);
        uint256 netWad = (quoteIn - fee - extra) * quoteScale;
        shares = genesis ? netWad : FullMath.mulDiv(netWad, totalShares, eq);
        if (shares == 0) revert ZeroAmount();

        // Effects before the token pull. A fee-on-transfer quote token is rejected outright.
        if (fee > 0) {
            accruedProtocolFees += fee;
        }
        backing += quoteIn - fee;
        _creditShares(msg.sender, shares);
        _reanchor(ctx.pOracle, xTrader());
        _maybeRestrike();

        uint256 balBefore = quote.balanceOf(address(this));
        quote.safeTransferFrom(msg.sender, address(this), quoteIn);
        if (quote.balanceOf(address(this)) - balBefore != quoteIn) revert UnexpectedTransferAmount();
        emit BackingAdded(msg.sender, quoteIn, shares);
    }

    /// @return quoteOut Amount of quote token in NATIVE decimals (net of redeem fee).
    /// Redeem fee stays in Y for remaining LPs. When the last LP exits, the fee
    /// goes to the protocol instead — otherwise it would strand in the hook with 0 shares.
    function removeBacking(uint256 shares) external nonReentrant returns (uint256 quoteOut) {
        if (shares == 0) revert ZeroAmount();
        MarkCtx memory ctx = _markCtxOrLastFresh();
        uint256 live = sharesOf(msg.sender);
        if (shares > live) revert InsufficientShares();

        uint256 eq = _lpEquityAt(ctx.price);
        uint256 quoteOutWad = FullMath.mulDiv(shares, eq, totalShares);
        uint256 grossOut = quoteOutWad / quoteScale;
        uint256 fee = FullMath.mulDivRoundingUp(grossOut, _feeBps(3, redeemFeeBps, ctx.price, grossOut * quoteScale), BPS);
        quoteOut = grossOut - fee;
        if (quoteOut == 0) revert ZeroAmount();

        bool lastLp = shares == totalShares;
        _debitShares(msg.sender, shares);
        if (lastLp && fee > 0) {
            accruedProtocolFees += fee;
            backing -= quoteOut + fee;
        } else {
            backing -= quoteOut;
        }
        _reanchor(ctx.pOracle, xTrader());
        _maybeRestrike();
        quote.safeTransfer(msg.sender, quoteOut);
        emit BackingRemoved(msg.sender, shares, quoteOut);
    }

    // ─── fees ───────────────────────────────────────────────────────

    /// @notice Split a swap fee (native quote units): protocol cut accrues,
    /// the remainder stays in the hook balance and raises Y for all LP shares.
    /// @return share The protocol's cut (native units). It leaves Y; the rest stays in Y.
    function _accrueSwapFee(uint256 feeQuote) internal returns (uint256 share) {
        if (feeQuote == 0 || protocolFeeBps == 0) return 0;
        share = FullMath.mulDiv(feeQuote, protocolFeeBps, BPS);
        accruedProtocolFees += share;
    }

    /// @notice Push accrued protocol fees to the treasury. Permissionless:
    /// anyone can trigger, funds can only go to the protocol treasury.
    function collectProtocolFees() external nonReentrant returns (uint256 amount) {
        amount = accruedProtocolFees;
        if (amount == 0) revert NothingToCollect();
        address to = protocolTreasury();
        if (to == address(0)) revert TreasuryRequired();
        accruedProtocolFees = 0;
        quote.safeTransfer(to, amount);
        emit ProtocolFeesCollected(to, amount);
    }

    /// @notice Protocol fee recipient, read live from the protocol contract (the factory).
    function protocolTreasury() public view returns (address) {
        address p = protocol;
        return p == address(0) ? address(0) : IFPoolsProtocolConfig(p).treasury();
    }

    /// @notice Owner-only. Sends quote tokens that were transferred to the hook outside
    /// `addBacking` (they never counted as backing) to `to`. Cannot touch `backing` or fees.
    function sweepExcess(address to) external onlyOwner nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert TreasuryRequired();
        uint256 balance = quote.balanceOf(address(this));
        uint256 owed = backing + accruedProtocolFees;
        amount = balance > owed ? balance - owed : 0;
        if (amount == 0) revert NothingToCollect();
        quote.safeTransfer(to, amount);
        emit ExcessSwept(to, amount);
    }

    // ─── oracle anchor ──────────────────────────────────────────────

    /// @notice Refresh. The mark is a function of the live oracle and is correct without this
    /// call; `sync` rewrites the anchor at the current oracle price, and re-strikes the market
    /// if the mark has collapsed (see `_maybeRestrike`). Permissionless; the relayer calls it.
    function sync() external nonReentrant {
        MarkCtx memory ctx = _markCtx();
        _reanchor(ctx.pOracle, xTrader());
        _maybeRestrike();
    }

    /// @dev Re-strike (split) once the mark leaves [1/100, 100] x its strike: the mark resets to the
    /// underlying's price and every synth balance is scaled by the same factor, so no holder's
    /// value changes. An empty book (`X_trader == 0`, no claims) is re-pegged to the oracle.
    /// Never while the PoolManager is unlocked: synth in flight there (a pending settle or take)
    /// is counted in old units, and scaling it mid-transaction could let a caller move tokens
    /// across the split at the wrong price. Swaps always run unlocked, so they never re-strike;
    /// the next `sync` or backing change does.
    function _maybeRestrike() internal {
        if (poolManager.isUnlocked()) return;
        if (risk.restrikeDue()) {
            synth.restrike(risk.restrike());
        } else if (risk.repegDue()) {
            risk.repeg();
        }
    }

    /// @dev Read the oracle once and derive the mark. Reverts if the oracle does.
    function _markCtx() internal view returns (MarkCtx memory ctx) {
        ctx.pOracle = oracle.price();
        ctx.price = risk.markAt(ctx.pOracle);
    }

    /// @dev Like `_markCtx`, but if the oracle cannot answer (stale feed, paused token) use the
    /// anchored oracle price and mark: the last fresh mark. Used only by `removeBacking`, so
    /// LP exit stays open while the oracle is down. Swaps and `addBacking` still revert.
    function _markCtxOrLastFresh() internal view returns (MarkCtx memory ctx) {
        try oracle.price() returns (uint256 p) {
            if (p != 0) {
                ctx.pOracle = p;
                ctx.price = risk.markAt(p);
                return ctx;
            }
        } catch {}
        ctx.pOracle = risk.lastOraclePrice();
        ctx.price = risk.markAt(ctx.pOracle);
    }

    // ─── dynamic fees (target band on s = T / Y) ────────────────────

    /// @dev Fee (BPS) for one action: `baseBps` plus the band surcharge for the long share
    /// `s = T / Y` the action leaves behind. `kind`: 0 buy, 1 sell, 2 LP add, 3 LP exit.
    /// `notionalWad` is the quote amount (WAD) moved. Buys and LP exits push `s` up and pay
    /// above the band; sells and LP adds push it down and pay below. Landing inside the band,
    /// or moving `s` toward it, pays nothing extra. Ramps linearly to `maxSurchargeBps` at
    /// s = 100% (above) or s = 0 (below).
    function _feeBps(uint8 kind, uint256 baseBps, uint256 mark, uint256 notionalWad)
        internal
        view
        returns (uint256)
    {
        return _bandFeeBps(kind, baseBps, mark, notionalWad) + _ageSurchargeBps();
    }

    /// @notice Stale-quote surcharge (BPS) at the current oracle age and leverage:
    /// `ageFeeMilliBps/1000 * L * sqrt(age + 1s)`, capped at `maxAgeSurchargeBps`. The oracle can lag
    /// the real price by ~sqrt(age) of volatility, and the mark moves L times that, so someone who
    /// sees the real price first can extract `L * gap` from the LP. This charges that expected gap.
    /// A fresh report still carries ~1 s of transport lag, hence `age + 1`. Zero if disabled or the
    /// oracle doesn't expose an observation time. An oracle that cannot answer (closed market, feed
    /// down) reads as very old and pays the cap: only `removeBacking` can act in that state.
    function _ageSurchargeBps() internal view returns (uint256) {
        uint256 coef = ageFeeMilliBps;
        if (coef == 0) return 0;
        uint256 age = oracleAgeSeconds();
        if (age == type(uint256).max) return 0;
        uint256 cap = maxAgeSurchargeBps;
        uint256 lev = risk.currentLeverage(yPool(), xTrader());
        uint256 sq = Math.sqrt((age + 1) * 1e6); // sqrt(age+1) * 1e3
        uint256 sur = FullMath.mulDiv(coef * sq, lev, 1e6 * WAD);
        return sur > cap ? cap : sur;
    }

    /// @notice Seconds since the oracle's last observation, or `type(uint256).max` if the oracle
    /// does not expose one.
    function oracleAgeSeconds() public view returns (uint256) {
        try IOracleAge(address(oracle)).lastObservationsTimestamp() returns (uint32 t) {
            if (t == 0 || t > block.timestamp) return type(uint256).max;
            return block.timestamp - t;
        } catch {
            return type(uint256).max;
        }
    }

    function _bandFeeBps(uint8 kind, uint256 baseBps, uint256 mark, uint256 notionalWad)
        internal
        view
        returns (uint256)
    {
        uint256 maxSur = maxSurchargeBps;
        if (maxSur == 0) return baseBps;
        uint256 y = yPool();
        uint256 claim = FullMath.mulDiv(xTrader(), mark, WAD);
        if (kind == 0) {
            claim += notionalWad;
            y += notionalWad;
        } else if (kind == 1) {
            if (notionalWad >= y) return baseBps;
            claim = notionalWad >= claim ? 0 : claim - notionalWad;
            y -= notionalWad;
        } else if (kind == 2) {
            y += notionalWad;
        } else {
            if (notionalWad >= y) return baseBps;
            y -= notionalWad;
        }
        uint256 s = FullMath.mulDiv(claim, BPS, y);
        if (s > BPS) s = BPS;
        bool pushUp = kind == 0 || kind == 3;
        if (pushUp) {
            uint256 high = bandHighBps;
            if (s > high) baseBps += FullMath.mulDiv(s - high, maxSur, BPS - high);
        } else {
            uint256 low = bandLowBps;
            if (s < low) baseBps += FullMath.mulDiv(low - s, maxSur, low);
        }
        return baseBps;
    }

    /// @dev Gross quote a sell must release so the seller nets `netOut` after the swap fee.
    /// The surcharge is read at the pre-fee notional; `netOut` approximates it.
    function _grossForSellOut(uint256 mark, uint256 netOut) internal view returns (uint256) {
        return FullMath.mulDivRoundingUp(netOut, BPS, BPS - _feeBps(1, swapFeeBps, mark, netOut * quoteScale));
    }

    /// @dev Write the post-change book into the anchor. Every change to `backing` or to
    /// `xTrader` must be followed by this call in the same transaction.
    function _reanchor(uint256 pOracle, uint256 xAfter) internal {
        risk.reanchor(pOracle, yPool(), xAfter);
    }

    function _lpEquityAt(uint256 mark) internal view returns (uint256) {
        uint256 y = yPool();
        uint256 claim = FullMath.mulDiv(xTrader(), mark, WAD);
        return claim >= y ? 0 : y - claim;
    }

    // ─── pool state views ───────────────────────────────────────────

    /// @notice LP backing in WAD (normalized to 1e18 regardless of token decimals).
    /// Tracked, not read from `balanceOf`, and excludes accrued protocol fees:
    /// protocol revenue and stray transfers are not LP backing.
    function yPool() public view returns (uint256) {
        return backing * quoteScale;
    }

    /// @notice Synthetic tokens held by traders. Tracked at every fill and recorded in the
    /// risk anchor; in-flight tokens sitting in the PoolManager mid-swap do not distort it.
    function xTrader() public view returns (uint256 x) {
        (x,) = risk.anchoredBook();
    }

    /// @notice Current mark (synth price, WAD) at the live oracle. If the oracle is stale or
    /// paused, the last anchored mark.
    function markPrice() public view returns (uint256) {
        return risk.markPrice();
    }

    /// @notice Fee (BPS) an action of `notionalWad` (WAD) would pay at the current mark, including
    /// the band surcharge. `kind`: 0 buy, 1 sell, 2 LP add, 3 LP exit. Used by `FPoolsLens`.
    function feeBps(uint8 kind, uint256 notionalWad) external view returns (uint256) {
        uint256 base = kind <= 1 ? swapFeeBps : (kind == 2 ? 0 : redeemFeeBps);
        return _feeBps(kind, base, risk.markPrice(), notionalWad);
    }

    // ─── internal helpers ───────────────────────────────────────────

    function _settleCurrency(Currency currency, uint256 amount) internal {
        poolManager.sync(currency);
        IERC20(Currency.unwrap(currency)).safeTransfer(address(poolManager), amount);
        poolManager.settle();
    }

    function _isBuySynth(PoolKey calldata key, SwapParams calldata params) internal view returns (bool) {
        bool synthIs0 = Currency.unwrap(key.currency0) == address(synth);
        return synthIs0 ? !params.zeroForOne : params.zeroForOne;
    }

    function _getInputOutput(PoolKey calldata key, SwapParams calldata params)
        internal
        pure
        returns (Currency input, Currency output)
    {
        return params.zeroForOne
            ? (key.currency0, key.currency1)
            : (key.currency1, key.currency0);
    }

    function _requirePool(PoolKey calldata key) internal view {
        if (!poolConfigured || PoolId.unwrap(key.toId()) != PoolId.unwrap(poolId)) revert UnconfiguredPool();
    }

    function _assertCanonicalKey(PoolKey calldata key) internal view {
        address t0 = Currency.unwrap(key.currency0);
        address t1 = Currency.unwrap(key.currency1);
        address s = address(synth);
        address q = address(quote);
        bool pairOk = (t0 == s && t1 == q) || (t0 == q && t1 == s);
        if (!pairOk || key.fee != poolFee || key.tickSpacing != tickSpacing) revert InvalidPoolKey();
    }

    /// @notice Live LP shares for `lp`. Wiped-epoch balances read as zero.
    function sharesOf(address lp) public view returns (uint256) {
        return lpShareEpoch[lp] == shareEpoch ? lpShares[lp] : 0;
    }

    function _creditShares(address lp, uint256 shares) internal {
        if (lpShareEpoch[lp] != shareEpoch) {
            lpShares[lp] = shares;
            lpShareEpoch[lp] = shareEpoch;
        } else {
            lpShares[lp] += shares;
        }
        totalShares += shares;
    }

    function _debitShares(address lp, uint256 shares) internal {
        lpShares[lp] -= shares;
        totalShares -= shares;
    }

    function _advanceShareEpoch() internal {
        unchecked {
            ++shareEpoch;
        }
        totalShares = 0;
        emit ShareEpochAdvanced(shareEpoch);
    }

    function _assertFitsInt128(uint256 amount) internal pure {
        if (amount > uint256(uint128(type(int128).max))) revert AmountTooLarge();
    }

    /// @dev Optional exact-in minOut via hookData. Empty hookData defers to the router.
    function _assertMinOut(bytes calldata hookData, uint256 amountOut) internal pure {
        if (hookData.length == 0) return;
        if (hookData.length != 32) revert Slippage();
        uint256 minOut = abi.decode(hookData, (uint256));
        if (amountOut < minOut) revert Slippage();
    }
}
