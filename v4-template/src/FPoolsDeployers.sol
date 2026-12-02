// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {FPoolsToken} from "./FPoolsToken.sol";
import {IOracle} from "./IOracle.sol";
import {OracleAdapter, IAggregatorV3} from "./OracleAdapter.sol";
import {TwapOracleAdapter} from "./TwapOracleAdapter.sol";
import {RiskManager} from "./RiskManager.sol";
import {FPoolsHook} from "./FPoolsHook.sol";
import {FPoolsHookFlags} from "./FPoolsHookFlags.sol";

/// @dev CREATE2 helpers. Internal so they inline; no extra contract size.
function _create2(address deployer, bytes32 salt, bytes memory init) pure returns (address) {
    return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, keccak256(init))))));
}

/// @notice CREATE2 deployer for FPoolsToken. Transfers ownership to the caller (the factory).
contract FPoolsTokenDeployer {
    function predict(bytes32 salt, string calldata name, string calldata symbol) external view returns (address) {
        return _create2(
            address(this), salt, abi.encodePacked(type(FPoolsToken).creationCode, abi.encode(name, symbol))
        );
    }

    function deploy(bytes32 salt, string calldata name, string calldata symbol) external returns (FPoolsToken synth) {
        synth = new FPoolsToken{salt: salt}(name, symbol);
        synth.transferOwnership(msg.sender);
    }
}

/// @notice CREATE2 deployer for Chainlink + TWAP oracles.
contract FPoolsOracleDeployer {
    function predictStock(
        bytes32 salt,
        address chainlinkFeed,
        uint256 maxStaleness,
        address tokenForPauseCheck,
        address sequencerFeed,
        uint256 maxWeekdayStaleness
    ) external view returns (address) {
        return _create2(
            address(this),
            salt,
            abi.encodePacked(
                type(OracleAdapter).creationCode,
                abi.encode(chainlinkFeed, maxStaleness, tokenForPauseCheck, sequencerFeed, maxWeekdayStaleness)
            )
        );
    }

    function deployStock(
        bytes32 salt,
        address chainlinkFeed,
        uint256 maxStaleness,
        address tokenForPauseCheck,
        address sequencerFeed,
        uint256 maxWeekdayStaleness
    ) external returns (OracleAdapter) {
        return new OracleAdapter{salt: salt}(
            IAggregatorV3(chainlinkFeed),
            maxStaleness,
            tokenForPauseCheck,
            IAggregatorV3(sequencerFeed),
            maxWeekdayStaleness
        );
    }

    function predictCrypto(
        bytes32 salt,
        address twapPool,
        address underlyingToken,
        address quoteToken,
        uint32 twapWindow,
        uint128 minLiquidity
    ) external view returns (address) {
        return _create2(
            address(this),
            salt,
            abi.encodePacked(
                type(TwapOracleAdapter).creationCode,
                abi.encode(twapPool, underlyingToken, quoteToken, twapWindow, minLiquidity)
            )
        );
    }

    function deployCrypto(
        bytes32 salt,
        address twapPool,
        address underlyingToken,
        address quoteToken,
        uint32 twapWindow,
        uint128 minLiquidity
    ) external returns (TwapOracleAdapter) {
        return new TwapOracleAdapter{salt: salt}(twapPool, underlyingToken, quoteToken, twapWindow, minLiquidity);
    }
}

/// @notice CREATE2 deployer for RiskManager. Transfers ownership to the caller (the factory).
contract FPoolsRiskDeployer {
    function predict(bytes32 salt, uint256 maxLeverage, address oracle, uint256 sigmaRef)
        external
        view
        returns (address)
    {
        return _create2(
            address(this),
            salt,
            abi.encodePacked(type(RiskManager).creationCode, abi.encode(maxLeverage, oracle, sigmaRef))
        );
    }

    function deploy(bytes32 salt, uint256 maxLeverage, IOracle oracle, uint256 sigmaRef)
        external
        returns (RiskManager risk)
    {
        risk = new RiskManager{salt: salt}(maxLeverage, oracle, sigmaRef);
        risk.transferOwnership(msg.sender);
    }
}

/// @notice CREATE2 deployer for FPoolsHook. Must stay under EIP-170; mining lives on FPoolsHookMiner.
contract FPoolsHookDeployer {
    function deploy(
        bytes32 salt,
        IPoolManager poolManager,
        FPoolsToken synth,
        IOracle oracle,
        RiskManager risk,
        IERC20 quote,
        FPoolsHook.FeeConfig calldata feeCfg
    ) external returns (FPoolsHook) {
        return new FPoolsHook{salt: salt}(poolManager, synth, oracle, risk, quote, feeCfg);
    }
}

/// @notice View miner for a hook salt whose CREATE2 address matches v4 permission flags.
/// Uses `deployer` (the FPoolsHookDeployer) as the CREATE2 sender.
/// FeeConfig is part of the initcode hash: a different fee schedule or owner
/// changes the mined address.
contract FPoolsHookMiner {
    uint160 internal constant FLAG_MASK = Hooks.ALL_HOOK_MASK;
    uint256 internal constant MINE_LIMIT = 160_444;

    error HookSaltNotFound();

    function mine(
        address deployer,
        IPoolManager poolManager,
        address synth,
        address oracle,
        address risk,
        address quote,
        FPoolsHook.FeeConfig calldata feeCfg
    ) external pure returns (bytes32 salt, address hook) {
        bytes32 initHash = keccak256(
            abi.encodePacked(
                type(FPoolsHook).creationCode, abi.encode(poolManager, synth, oracle, risk, quote, feeCfg)
            )
        );
        uint160 flags = FPoolsHookFlags.permissionFlags();
        for (uint256 i; i < MINE_LIMIT; ++i) {
            salt = bytes32(i);
            hook = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initHash)))));
            if (uint160(hook) & FLAG_MASK == flags) return (salt, hook);
        }
        revert HookSaltNotFound();
    }
}
