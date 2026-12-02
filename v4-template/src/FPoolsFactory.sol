// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FPoolsProtocol} from "./FPoolsProtocol.sol";

import {FPoolsToken} from "./FPoolsToken.sol";
import {IOracle} from "./IOracle.sol";
import {RiskManager} from "./RiskManager.sol";
import {FPoolsHook} from "./FPoolsHook.sol";
import {
    FPoolsTokenDeployer,
    FPoolsOracleDeployer,
    FPoolsRiskDeployer,
    FPoolsHookDeployer,
    FPoolsHookMiner
} from "./FPoolsDeployers.sol";

interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

/// @notice Factory for FPools markets. Anyone can create a book whose price
/// source is on the owner-managed allowlist (Chainlink feed or v3 TWAP pool).
///
/// Child bytecode lives on satellite CREATE2 deployers so this contract stays under
/// the 24,576-byte EIP-170 cap. A caller uses `mineStock` / `mineCrypto` to find a
/// hook salt, then `create*`.
contract FPoolsFactory is FPoolsProtocol {
    error BadName();
    error BadSymbol();
    error BadUnderlying();
    error BadOracle();
    error BadQuoteDecimals();
    error OracleNotAllowed();
    error AlreadyAllowed();
    error NotOnAllowlist();
    error TwapWindowTooShort();
    error BadLeverage();
    error CreationDisabled();

    enum OracleKind {
        Stock,
        Crypto
    }

    struct StockParams {
        string name;
        string symbol;
        string underlying;
        address chainlinkFeed;
        address tokenForPauseCheck;
        address sequencerFeed;
        uint256 maxStaleness;
        address hookOwner; // owns the deployed hook; initial protocol treasury
        uint256 maxLeverage; // L_max in WAD (e.g. 5e18)
        uint256 sigmaWad; // reference annual volatility for the decay term (WAD); 0 = off
    }

    struct CryptoParams {
        string name;
        string symbol;
        string underlying;
        address twapPool;
        address underlyingToken;
        uint32 twapWindow;
        uint128 minLiquidity;
        address hookOwner; // owns the deployed hook; initial protocol treasury
        uint256 maxLeverage; // L_max in WAD (e.g. 5e18)
        uint256 sigmaWad; // reference annual volatility for the decay term (WAD); 0 = off
    }

    /// @notice Uniform hook fee schedule for every market this factory creates.
    struct HookFees {
        uint16 swapFeeBps;
        uint16 protocolFeeBps;
        uint16 mintFeeBps;
        uint16 redeemFeeBps;
        uint16 bandLowBps; // T/Y floor of the target band (BPS); fees rise below it
        uint16 bandHighBps; // T/Y ceiling of the target band (BPS); fees rise above it
        uint16 maxSurchargeBps; // surcharge at the far edge of the range; 0 = dynamic fees off
    }

    struct Init {
        IPoolManager poolManager;
        address quoteToken;
        uint24 poolFee;
        int24 tickSpacing;
        HookFees hookFees;
        address owner;
        address treasury; // protocol treasury every hook reads (changeable by the owner)
        uint256 maxWeekdayStaleness; // 0 = weekday uses maxStaleness
        uint32 minTwapWindow; // 0 = any positive window; production 1800
    }

    struct Satellites {
        FPoolsTokenDeployer token;
        FPoolsOracleDeployer oracle;
        FPoolsRiskDeployer risk;
        FPoolsHookDeployer hook;
        FPoolsHookMiner miner;
    }

    struct Salts {
        bytes32 synth;
        bytes32 oracle;
        bytes32 risk;
        bytes32 hook;
    }

    struct PoolRecord {
        address hook;
        address synth;
        address oracle;
        address risk;
        address creator;
        OracleKind oracleKind;
        address chainlinkFeed;
        address twapPool;
        string name;
        string symbol;
        string underlying;
    }

    IPoolManager public immutable poolManager;
    address public immutable quoteToken;
    uint24 public immutable poolFee;
    int24 public immutable tickSpacing;

    // Hook fee schedule (immutable per factory; per-pool owner/treasury come from params)
    uint16 public immutable hookSwapFeeBps;
    uint16 public immutable hookProtocolFeeBps;
    uint16 public immutable hookMintFeeBps;
    uint16 public immutable hookRedeemFeeBps;
    uint16 public immutable hookBandLowBps;
    uint16 public immutable hookBandHighBps;
    uint16 public immutable hookMaxSurchargeBps;
    /// @notice Weekday heartbeat for every stock market this factory creates. 0 = off.
    uint256 public immutable maxWeekdayStaleness;
    /// @notice Minimum v3 TWAP window (seconds) for createCrypto. 0 = any positive window.
    uint32 public immutable minTwapWindow;

    FPoolsTokenDeployer public immutable tokenDeployer;
    FPoolsOracleDeployer public immutable oracleDeployer;
    FPoolsRiskDeployer public immutable riskDeployer;
    FPoolsHookDeployer public immutable hookDeployer;
    FPoolsHookMiner public immutable hookMiner;

    PoolRecord[] public pools;
    mapping(address => uint256) public indexOfHook; // 1-based
    mapping(address => bool) public allowedOracle;

    /// @notice True: anyone can create a market. False: creation is stopped. Reversible by the
    /// owner at any time. Existing markets are unaffected either way.
    bool public creationEnabled = true;

    event CreationEnabledSet(bool enabled);

    event OracleAllowed(address indexed oracle);
    event OracleUnallowed(address indexed oracle);

    event PoolCreated(
        address indexed hook,
        address indexed synth,
        address indexed creator,
        address oracle,
        address risk,
        OracleKind oracleKind,
        string name,
        string symbol,
        string underlying
    );

    constructor(Init memory init, Satellites memory d, address[] memory allowedOracles_)
        FPoolsProtocol(init.owner, init.treasury)
    {
        if (address(init.poolManager) == address(0) || init.quoteToken == address(0) || init.owner == address(0)) {
            revert ZeroAddress();
        }
        if (IERC20Decimals(init.quoteToken).decimals() > 18) revert BadQuoteDecimals();
        if (
            address(d.token) == address(0) || address(d.oracle) == address(0) || address(d.risk) == address(0)
                || address(d.hook) == address(0) || address(d.miner) == address(0)
        ) {
            revert ZeroAddress();
        }
        poolManager = init.poolManager;
        quoteToken = init.quoteToken;
        poolFee = init.poolFee;
        tickSpacing = init.tickSpacing;
        hookSwapFeeBps = init.hookFees.swapFeeBps;
        hookProtocolFeeBps = init.hookFees.protocolFeeBps;
        hookMintFeeBps = init.hookFees.mintFeeBps;
        hookRedeemFeeBps = init.hookFees.redeemFeeBps;
        hookBandLowBps = init.hookFees.bandLowBps;
        hookBandHighBps = init.hookFees.bandHighBps;
        hookMaxSurchargeBps = init.hookFees.maxSurchargeBps;
        maxWeekdayStaleness = init.maxWeekdayStaleness;
        minTwapWindow = init.minTwapWindow;
        tokenDeployer = d.token;
        oracleDeployer = d.oracle;
        riskDeployer = d.risk;
        hookDeployer = d.hook;
        hookMiner = d.miner;
        uint256 n = allowedOracles_.length;
        for (uint256 i; i < n; ++i) {
            _allowOracle(allowedOracles_[i]);
        }
    }

    /// @notice FeeConfig for a pool owned by `hookOwner`. Part of the hook initcode,
    /// so mine and create must agree on it.
    function _feeConfig(address hookOwner) internal view returns (FPoolsHook.FeeConfig memory) {
        if (hookOwner == address(0)) revert ZeroAddress();
        return FPoolsHook.FeeConfig({
            swapFeeBps: hookSwapFeeBps,
            protocolFeeBps: hookProtocolFeeBps,
            mintFeeBps: hookMintFeeBps,
            redeemFeeBps: hookRedeemFeeBps,
            bandLowBps: hookBandLowBps,
            bandHighBps: hookBandHighBps,
            maxSurchargeBps: hookMaxSurchargeBps,
            owner: hookOwner,
            protocol: address(this),
            poolFee: poolFee,
            tickSpacing: tickSpacing,
            ageFeeMilliBps: 0,
            maxAgeSurchargeBps: 0
        });
    }

    function setCreationEnabled(bool enabled) external onlyOwner {
        creationEnabled = enabled;
        emit CreationEnabledSet(enabled);
    }

    function addAllowedOracle(address oracle) external onlyOwner {
        _allowOracle(oracle);
    }

    function removeAllowedOracle(address oracle) external onlyOwner {
        if (!allowedOracle[oracle]) revert NotOnAllowlist();
        allowedOracle[oracle] = false;
        emit OracleUnallowed(oracle);
    }

    function poolCount() external view returns (uint256) {
        return pools.length;
    }

    function hookAt(uint256 index) external view returns (address) {
        return pools[index].hook;
    }

    function getPool(address hook) external view returns (PoolRecord memory) {
        uint256 i = indexOfHook[hook];
        if (i == 0) revert ZeroAddress();
        return pools[i - 1];
    }

    function mineStock(StockParams calldata p, bytes32 synthSalt, bytes32 oracleSalt, bytes32 riskSalt)
        external
        view
        returns (bytes32 hookSalt, address hook, address synth, address oracle, address risk)
    {
        _validateMeta(p.name, p.symbol, p.underlying);
        if (p.maxLeverage == 0) revert BadLeverage();
        if (p.chainlinkFeed == address(0) || p.maxStaleness == 0) revert BadOracle();
        _requireAllowedOracle(p.chainlinkFeed);
        synth = tokenDeployer.predict(synthSalt, p.name, p.symbol);
        oracle = oracleDeployer.predictStock(
            oracleSalt,
            p.chainlinkFeed,
            p.maxStaleness,
            p.tokenForPauseCheck,
            p.sequencerFeed,
            maxWeekdayStaleness
        );
        risk = riskDeployer.predict(riskSalt, p.maxLeverage, oracle, p.sigmaWad);
        (hookSalt, hook) = _mineHook(synth, oracle, risk, p.hookOwner);
    }

    function mineCrypto(CryptoParams calldata p, bytes32 synthSalt, bytes32 oracleSalt, bytes32 riskSalt)
        external
        view
        returns (bytes32 hookSalt, address hook, address synth, address oracle, address risk)
    {
        _validateMeta(p.name, p.symbol, p.underlying);
        if (p.maxLeverage == 0) revert BadLeverage();
        if (p.twapPool == address(0) || p.underlyingToken == address(0) || p.twapWindow == 0) {
            revert BadOracle();
        }
        if (p.twapWindow < minTwapWindow) revert TwapWindowTooShort();
        _requireAllowedOracle(p.twapPool);
        synth = tokenDeployer.predict(synthSalt, p.name, p.symbol);
        oracle = oracleDeployer.predictCrypto(
            oracleSalt, p.twapPool, p.underlyingToken, quoteToken, p.twapWindow, p.minLiquidity
        );
        risk = riskDeployer.predict(riskSalt, p.maxLeverage, oracle, p.sigmaWad);
        (hookSalt, hook) = _mineHook(synth, oracle, risk, p.hookOwner);
    }

    /// @dev Split out of mine* to keep those frames under the stack limit.
    function _mineHook(address synth, address oracle, address risk, address hookOwner)
        internal
        view
        returns (bytes32 hookSalt, address hook)
    {
        return hookMiner.mine(
            address(hookDeployer), poolManager, synth, oracle, risk, quoteToken, _feeConfig(hookOwner)
        );
    }

    function createStock(StockParams calldata p, Salts calldata salts) external returns (address hook) {
        if (!creationEnabled) revert CreationDisabled();
        _validateMeta(p.name, p.symbol, p.underlying);
        if (p.maxLeverage == 0) revert BadLeverage();
        if (p.chainlinkFeed == address(0) || p.maxStaleness == 0) revert BadOracle();
        _requireAllowedOracle(p.chainlinkFeed);

        FPoolsToken synth = tokenDeployer.deploy(salts.synth, p.name, p.symbol);
        IOracle oracle = _deployStockOracle(p, salts.oracle);
        RiskManager risk = riskDeployer.deploy(salts.risk, p.maxLeverage, oracle, p.sigmaWad);
        hook = _wire(synth, oracle, risk, salts.hook, _feeConfig(p.hookOwner));
        _push(
            hook,
            address(synth),
            address(oracle),
            address(risk),
            OracleKind.Stock,
            p.chainlinkFeed,
            address(0),
            p.name,
            p.symbol,
            p.underlying
        );
    }

    function _deployStockOracle(StockParams calldata p, bytes32 oracleSalt) internal returns (IOracle) {
        return IOracle(
            address(
                oracleDeployer.deployStock(
                    oracleSalt,
                    p.chainlinkFeed,
                    p.maxStaleness,
                    p.tokenForPauseCheck,
                    p.sequencerFeed,
                    maxWeekdayStaleness
                )
            )
        );
    }

    function createCrypto(CryptoParams calldata p, Salts calldata salts) external returns (address hook) {
        if (!creationEnabled) revert CreationDisabled();
        _validateMeta(p.name, p.symbol, p.underlying);
        if (p.maxLeverage == 0) revert BadLeverage();
        if (p.twapPool == address(0) || p.underlyingToken == address(0) || p.twapWindow == 0) {
            revert BadOracle();
        }
        if (p.twapWindow < minTwapWindow) revert TwapWindowTooShort();
        _requireAllowedOracle(p.twapPool);

        FPoolsToken synth = tokenDeployer.deploy(salts.synth, p.name, p.symbol);
        IOracle oracle = IOracle(
            address(
                oracleDeployer.deployCrypto(
                    salts.oracle, p.twapPool, p.underlyingToken, quoteToken, p.twapWindow, p.minLiquidity
                )
            )
        );
        RiskManager risk = riskDeployer.deploy(salts.risk, p.maxLeverage, oracle, p.sigmaWad);
        hook = _wire(synth, oracle, risk, salts.hook, _feeConfig(p.hookOwner));
        _push(
            hook,
            address(synth),
            address(oracle),
            address(risk),
            OracleKind.Crypto,
            address(0),
            p.twapPool,
            p.name,
            p.symbol,
            p.underlying
        );
    }

    function _wire(
        FPoolsToken synth,
        IOracle oracle,
        RiskManager risk,
        bytes32 hookSalt,
        FPoolsHook.FeeConfig memory feeCfg
    ) internal returns (address hookAddr) {
        FPoolsHook hook =
            hookDeployer.deploy(hookSalt, poolManager, synth, oracle, risk, IERC20(quoteToken), feeCfg);
        hookAddr = address(hook);

        synth.setMinter(hookAddr);
        synth.renounceOwnership();
        uint256 px = oracle.price();
        risk.initialize(px, px);
        risk.transferOwnership(hookAddr);

        (Currency c0, Currency c1) = address(synth) < quoteToken
            ? (Currency.wrap(address(synth)), Currency.wrap(quoteToken))
            : (Currency.wrap(quoteToken), Currency.wrap(address(synth)));
        poolManager.initialize(
            PoolKey({
                currency0: c0, currency1: c1, fee: poolFee, tickSpacing: tickSpacing, hooks: IHooks(hookAddr)
            }),
            TickMath.getSqrtPriceAtTick(0)
        );
    }

    function _push(
        address hook,
        address synth,
        address oracle,
        address risk,
        OracleKind kind,
        address feed,
        address twap,
        string memory name,
        string memory symbol,
        string memory underlying
    ) internal {
        pools.push(
            PoolRecord({
                hook: hook,
                synth: synth,
                oracle: oracle,
                risk: risk,
                creator: msg.sender,
                oracleKind: kind,
                chainlinkFeed: feed,
                twapPool: twap,
                name: name,
                symbol: symbol,
                underlying: underlying
            })
        );
        indexOfHook[hook] = pools.length;
        emit PoolCreated(hook, synth, msg.sender, oracle, risk, kind, name, symbol, underlying);
    }

    function _validateMeta(string memory name, string memory symbol, string memory underlying) internal pure {
        uint256 n = bytes(name).length;
        uint256 s = bytes(symbol).length;
        uint256 u = bytes(underlying).length;
        if (n == 0 || n > 32) revert BadName();
        if (s == 0 || s > 32) revert BadSymbol();
        if (u == 0 || u > 12) revert BadUnderlying();
    }

    function _allowOracle(address oracle) internal {
        if (oracle == address(0)) revert ZeroAddress();
        if (allowedOracle[oracle]) revert AlreadyAllowed();
        allowedOracle[oracle] = true;
        emit OracleAllowed(oracle);
    }

    function _requireAllowedOracle(address oracle) internal view {
        if (!allowedOracle[oracle]) revert OracleNotAllowed();
    }
}
