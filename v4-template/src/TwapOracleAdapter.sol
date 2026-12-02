// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {IOracle} from "./IOracle.sol";

/// @notice Minimal Uniswap v3 pool surface used as a TWAP oracle.
/// @dev Prefer `observe` over `observations(i)` — Uniswap interpolates onchain
///      and a single call cannot tear across a block.
interface IUniswapV3PoolOracle {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function liquidity() external view returns (uint128);

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
}

interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

/// @notice Uniswap v3 TWAP → underlying/USD in 1e18.
///
/// Follows Uniswap OracleLibrary.consult / getQuoteAtTick:
///   observe([secondsAgo, 0]), arithmetic mean tick, round toward -inf,
///   then quote `10**baseDecimals` of the underlying in the quote token.
/// Never reads slot0 price.
contract TwapOracleAdapter is IOracle {
    error ZeroAddress();
    error ZeroWindow();
    error BadPoolTokens();
    error ThinLiquidity();
    error InvalidPrice();

    IUniswapV3PoolOracle public immutable pool;
    address public immutable baseToken;
    address public immutable quoteToken;
    uint32 public immutable twapWindow;
    uint128 public immutable minLiquidity;
    uint8 public immutable baseDecimals;
    uint8 public immutable quoteDecimals;

    constructor(
        address pool_,
        address baseToken_,
        address quoteToken_,
        uint32 twapWindow_,
        uint128 minLiquidity_
    ) {
        if (pool_ == address(0) || baseToken_ == address(0) || quoteToken_ == address(0)) {
            revert ZeroAddress();
        }
        if (twapWindow_ == 0) revert ZeroWindow();
        if (twapWindow_ == type(uint32).max) revert ZeroWindow();

        IUniswapV3PoolOracle p = IUniswapV3PoolOracle(pool_);
        address t0 = p.token0();
        address t1 = p.token1();
        bool pairOk = (t0 == baseToken_ && t1 == quoteToken_) || (t0 == quoteToken_ && t1 == baseToken_);
        if (!pairOk) revert BadPoolTokens();

        pool = p;
        baseToken = baseToken_;
        quoteToken = quoteToken_;
        twapWindow = twapWindow_;
        minLiquidity = minLiquidity_;
        baseDecimals = IERC20Decimals(baseToken_).decimals();
        quoteDecimals = IERC20Decimals(quoteToken_).decimals();
    }

    function price() external view override returns (uint256) {
        if (pool.liquidity() < minLiquidity) revert ThinLiquidity();

        int24 tick = _consultTick();
        uint256 oneBase = 10 ** uint256(baseDecimals);
        if (oneBase > type(uint128).max) revert InvalidPrice();

        uint256 quoteAmount = _getQuoteAtTick(tick, uint128(oneBase), baseToken, quoteToken);
        if (quoteAmount == 0) revert InvalidPrice();

        uint8 qDec = quoteDecimals;
        if (qDec == 18) return quoteAmount;
        if (qDec < 18) return quoteAmount * (10 ** (18 - qDec));
        return quoteAmount / (10 ** (qDec - 18));
    }

    /// @dev Uniswap OracleLibrary.consult, excluding the current block:
    /// observe([window+1, 1]), mean tick over `window` seconds, round toward -inf.
    function _consultTick() internal view returns (int24 arithmeticMeanTick) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = twapWindow + 1;
        secondsAgos[1] = 1;

        (int56[] memory tickCumulatives,) = pool.observe(secondsAgos);

        int56 tickCumulativesDelta = tickCumulatives[1] - tickCumulatives[0];
        int56 window = int56(uint56(twapWindow));
        arithmeticMeanTick = int24(tickCumulativesDelta / window);
        if (tickCumulativesDelta < 0 && (tickCumulativesDelta % window != 0)) {
            arithmeticMeanTick--;
        }
    }

    /// @dev Uniswap OracleLibrary.getQuoteAtTick with v4 TickMath.getSqrtPriceAtTick.
    function _getQuoteAtTick(int24 tick, uint128 baseAmount, address base, address quote)
        internal
        pure
        returns (uint256 quoteAmount)
    {
        uint160 sqrtRatioX96 = TickMath.getSqrtPriceAtTick(tick);

        if (sqrtRatioX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtRatioX96) * sqrtRatioX96;
            quoteAmount = base < quote
                ? FullMath.mulDiv(ratioX192, baseAmount, 1 << 192)
                : FullMath.mulDiv(1 << 192, baseAmount, ratioX192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtRatioX96, sqrtRatioX96, 1 << 64);
            quoteAmount = base < quote
                ? FullMath.mulDiv(ratioX128, baseAmount, 1 << 128)
                : FullMath.mulDiv(1 << 128, baseAmount, ratioX128);
        }
    }
}
