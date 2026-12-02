// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {console2} from "forge-std/console2.sol";

import {FPoolsToken} from "../src/FPoolsToken.sol";
import {IOracle} from "../src/IOracle.sol";
import {OracleAdapter, IAggregatorV3} from "../src/OracleAdapter.sol";
import {TwapOracleAdapter} from "../src/TwapOracleAdapter.sol";
import {RiskManager} from "../src/RiskManager.sol";
import {FPoolsHook} from "../src/FPoolsHook.sol";
import {FPoolsHookFlags} from "../src/FPoolsHookFlags.sol";
import {FPoolsProtocol} from "../src/FPoolsProtocol.sol";

/// @notice Deploys the full FPools protocol stack.
///
/// Reads configuration from FPOOLS_CONFIG env or default script/config/tsla.json.
/// Does not use BaseScript — that path is for template Counter demos and hookmate
/// canonical addresses per chainId, not Robinhood-specific deploys.
///
/// Hook deploy (v4-periphery / uniswap-v4-hooks skill):
///   1. Deploy synth, oracle, risk first (constructor args for the hook).
///   2. HookMiner.find(CREATE2_FACTORY, FPoolsHook.permissionFlags(), ...).
///   3. `new FPoolsHook{salt: salt}(...)` — BaseHook constructor validates address bits.
///   4. poolManager.initialize(PoolKey with IHooks(hook), ...) triggers afterInitialize.
///
/// Usage:
///   forge script script/DeployFPools.s.sol \
///     --rpc-url <RPC_URL> \
///     --private-key <KEY> \
///     --broadcast
///
/// Other assets:
///   FPOOLS_CONFIG=script/config/nvda.json forge script ...   (stock / Chainlink)
///   FPOOLS_CONFIG=script/config/pons.json forge script ...      (crypto / 1h TWAP)
///   FPOOLS_CONFIG=script/config/pons-60.json forge script ...   (crypto / 60s TWAP)
contract DeployFPoolsScript is Script {
    error UnknownOracleKind();

    /// @dev Same as forge-std CREATE2_FACTORY / v4-periphery CREATE2 deployer proxy.
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    struct Config {
        string oracleKind;
        address poolManager;
        address quoteToken;
        address chainlinkFeed;
        address tokenForPauseCheck;
        address sequencerFeed;
        uint256 maxStaleness;
        uint256 maxWeekdayStaleness;
        address streamsAdapter; // oracleKind "streams": pre-deployed DataStreamsOracleAdapter
        address twapPool;
        uint32 twapWindow;
        uint128 minLiquidity;
        address underlyingToken;
        uint24 poolFee;
        int24 tickSpacing;
        string synthName;
        string synthSymbol;
        uint16 swapFeeBps;
        uint16 protocolFeeBps;
        uint16 mintFeeBps;
        uint16 redeemFeeBps;
        address protocolTreasury; // zero = default to the broadcast sender (standalone deploys only)
        address protocol; // existing FPoolsProtocol / factory to read the treasury from; zero = deploy one
        uint256 maxLeverageWad; // 0 = keep RiskManager default (5×)
        uint32 ageFeeMilliBps; // stale-quote fee coefficient (milli-bps per 1x per sqrt(s)); 0 = off
        uint16 maxAgeSurchargeBps;
        uint256 sigmaWad; // reference annual volatility for the decay term (WAD); 0 = off
    }

    function _configPath() internal view returns (string memory) {
        try vm.envString("FPOOLS_CONFIG") returns (string memory path) {
            return path;
        } catch {
            return "script/config/tsla.json";
        }
    }

    function _readConfig() internal view returns (Config memory c) {
        string memory json = vm.readFile(_configPath());
        c.oracleKind = vm.parseJsonString(json, ".oracleKind");
        c.poolManager = vm.parseJsonAddress(json, ".poolManager");
        c.quoteToken = vm.parseJsonAddress(json, ".quoteToken");
        c.poolFee = uint24(vm.parseJsonUint(json, ".poolFee"));
        c.tickSpacing = int24(int256(vm.parseJsonUint(json, ".tickSpacing")));
        c.synthName = vm.parseJsonString(json, ".synthName");
        c.synthSymbol = vm.parseJsonString(json, ".synthSymbol");
        c.swapFeeBps = uint16(vm.parseJsonUint(json, ".swapFeeBps"));
        c.protocolFeeBps = uint16(vm.parseJsonUint(json, ".protocolFeeBps"));
        c.mintFeeBps = uint16(vm.parseJsonUint(json, ".mintFeeBps"));
        c.redeemFeeBps = uint16(vm.parseJsonUint(json, ".redeemFeeBps"));
        c.protocolTreasury = vm.parseJsonAddress(json, ".protocolTreasury");
        try vm.parseJsonAddress(json, ".protocol") returns (address p) {
            c.protocol = p;
        } catch {
            c.protocol = address(0);
        }
        try vm.parseJsonUint(json, ".maxLeverageWad") returns (uint256 lev) {
            c.maxLeverageWad = lev;
        } catch {
            c.maxLeverageWad = 0;
        }
        try vm.parseJsonUint(json, ".ageFeeMilliBps") returns (uint256 v) {
            c.ageFeeMilliBps = uint32(v);
        } catch {}
        try vm.parseJsonUint(json, ".maxAgeSurchargeBps") returns (uint256 v) {
            c.maxAgeSurchargeBps = uint16(v);
        } catch {}
        try vm.parseJsonUint(json, ".sigmaWad") returns (uint256 sigma) {
            c.sigmaWad = sigma;
        } catch {
            c.sigmaWad = 0;
        }

        bytes32 kind = keccak256(bytes(c.oracleKind));
        if (kind == keccak256("stock")) {
            c.chainlinkFeed = vm.parseJsonAddress(json, ".chainlinkFeed");
            c.tokenForPauseCheck = vm.parseJsonAddress(json, ".tokenForPauseCheck");
            c.sequencerFeed = vm.parseJsonAddress(json, ".sequencerFeed");
            c.maxStaleness = vm.parseJsonUint(json, ".maxStaleness");
            c.maxWeekdayStaleness = vm.parseJsonUint(json, ".maxWeekdayStaleness");
        } else if (kind == keccak256("streams")) {
            c.streamsAdapter = vm.parseJsonAddress(json, ".streamsAdapter");
        } else if (kind == keccak256("crypto")) {
            c.twapPool = vm.parseJsonAddress(json, ".twapPool");
            c.twapWindow = uint32(vm.parseJsonUint(json, ".twapWindow"));
            c.minLiquidity = uint128(vm.parseJsonUint(json, ".minLiquidity"));
            c.underlyingToken = vm.parseJsonAddress(json, ".underlyingToken");
        } else {
            revert UnknownOracleKind();
        }
    }

    function _deployOracle(Config memory c) internal returns (IOracle oracle) {
        bytes32 kind = keccak256(bytes(c.oracleKind));
        if (kind == keccak256("stock")) {
            return IOracle(
                address(
                    new OracleAdapter(
                        IAggregatorV3(c.chainlinkFeed),
                        c.maxStaleness,
                        c.tokenForPauseCheck,
                        IAggregatorV3(c.sequencerFeed),
                        c.maxWeekdayStaleness
                    )
                )
            );
        }
        if (kind == keccak256("streams")) {
            return IOracle(c.streamsAdapter);
        }
        if (kind == keccak256("crypto")) {
            return IOracle(
                address(
                    new TwapOracleAdapter(c.twapPool, c.underlyingToken, c.quoteToken, c.twapWindow, c.minLiquidity)
                )
            );
        }
        revert UnknownOracleKind();
    }

    function run() public {
        string memory configPath = _configPath();
        console2.log("FPOOLS_CONFIG:", configPath);
        Config memory c = _readConfig();
        IPoolManager poolManager = IPoolManager(c.poolManager);

        vm.startBroadcast();

        // The hook belongs to whoever broadcasts this deploy. CREATE2 runs through
        // the deployer proxy, so the owner must be an explicit constructor arg.
        (, address deployer,) = vm.readCallers();
        address protocol = c.protocol;
        if (protocol == address(0)) {
            protocol = address(new FPoolsProtocol(deployer, c.protocolTreasury == address(0) ? deployer : c.protocolTreasury));
        }
        FPoolsHook.FeeConfig memory feeCfg = FPoolsHook.FeeConfig({
            swapFeeBps: c.swapFeeBps,
            protocolFeeBps: c.protocolFeeBps,
            mintFeeBps: c.mintFeeBps,
            redeemFeeBps: c.redeemFeeBps,
            bandLowBps: 0, bandHighBps: 0, maxSurchargeBps: 0,
            owner: deployer,
            protocol: protocol,
            poolFee: c.poolFee,
            tickSpacing: c.tickSpacing,
            ageFeeMilliBps: c.ageFeeMilliBps,
            maxAgeSurchargeBps: c.maxAgeSurchargeBps
        });

        FPoolsToken synth = new FPoolsToken(c.synthName, c.synthSymbol);
        IOracle oracle = _deployOracle(c);
        uint256 maxLev = c.maxLeverageWad == 0 ? 5e18 : c.maxLeverageWad;
        RiskManager risk = new RiskManager(maxLev, oracle, c.sigmaWad);

        FPoolsHook hook = _deployHook(poolManager, synth, oracle, risk, c.quoteToken, feeCfg);

        synth.setMinter(address(hook));
        synth.renounceOwnership();
        uint256 oraclePrice = oracle.price();
        risk.initialize(oraclePrice, oraclePrice);
        risk.transferOwnership(address(hook));

        _initializePool(poolManager, c, synth, hook);

        vm.stopBroadcast();

        console2.log("FPoolsToken:", address(synth));
        console2.log("Oracle:", address(oracle));
        console2.log("oracleKind:", c.oracleKind);
        console2.log("RiskManager:", address(risk));
        console2.log("FPoolsHook:", address(hook));
        console2.log("PoolManager:", c.poolManager);
        console2.log("Oracle price (WAD):", oraclePrice);
        console2.log("Quote scale:", hook.quoteScale());
        console2.log("Hook owner:", hook.owner());
        console2.log("Protocol:", protocol);
        console2.log("Treasury:", hook.protocolTreasury());
        console2.log("swapFeeBps:", hook.swapFeeBps());
        console2.log("protocolFeeBps:", hook.protocolFeeBps());
        console2.log("mintFeeBps:", hook.mintFeeBps());
        console2.log("redeemFeeBps:", hook.redeemFeeBps());
        console2.log("maxLeverage:", risk.maxLeverage());
        console2.log("sigmaRef:", risk.sigmaRef());
    }

    function _deployHook(
        IPoolManager poolManager,
        FPoolsToken synth,
        IOracle oracle,
        RiskManager risk,
        address quoteToken,
        FPoolsHook.FeeConfig memory feeCfg
    ) internal returns (FPoolsHook hook) {
        bytes memory constructorArgs = abi.encode(poolManager, synth, oracle, risk, quoteToken, feeCfg);
        (address hookAddress, bytes32 salt) = HookMiner.find(
            CREATE2_DEPLOYER, FPoolsHookFlags.permissionFlags(), type(FPoolsHook).creationCode, constructorArgs
        );

        hook = new FPoolsHook{salt: salt}(poolManager, synth, oracle, risk, IERC20(quoteToken), feeCfg);
        require(address(hook) == hookAddress, "Hook Address Mismatch");
    }

    function _initializePool(
        IPoolManager poolManager,
        Config memory c,
        FPoolsToken synth,
        FPoolsHook hook
    ) internal {
        (Currency c0, Currency c1) = address(synth) < c.quoteToken
            ? (Currency.wrap(address(synth)), Currency.wrap(c.quoteToken))
            : (Currency.wrap(c.quoteToken), Currency.wrap(address(synth)));
        poolManager.initialize(
            PoolKey({currency0: c0, currency1: c1, fee: c.poolFee, tickSpacing: c.tickSpacing, hooks: IHooks(hook)}),
            TickMath.getSqrtPriceAtTick(0)
        );
    }
}
