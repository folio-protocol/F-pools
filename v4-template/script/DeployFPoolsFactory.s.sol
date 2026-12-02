// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {console2} from "forge-std/console2.sol";

import {FPoolsFactory} from "../src/FPoolsFactory.sol";
import {FPoolsLens} from "../src/FPoolsLens.sol";
import {
    FPoolsTokenDeployer,
    FPoolsOracleDeployer,
    FPoolsRiskDeployer,
    FPoolsHookDeployer,
    FPoolsHookMiner
} from "../src/FPoolsDeployers.sol";

/// @notice Deploys satellite CREATE2 deployers + the permissionless FPools factory.
///
///   forge script script/DeployFPoolsFactory.s.sol --rpc-url <RPC> --broadcast
contract DeployFPoolsFactoryScript is Script {
    address internal constant QUOTE = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    uint24 internal constant POOL_FEE = 3000;
    int24 internal constant TICK_SPACING = 60;

    // Hook fee schedule for every market this factory creates (owner/treasury per pool).
    uint16 internal constant SWAP_FEE_BPS = 30; // 0.30% of quote notional
    uint16 internal constant PROTOCOL_FEE_BPS = 5000; // 50% of the swap fee
    uint16 internal constant MINT_FEE_BPS = 10; // 0.10% on addBacking
    uint16 internal constant REDEEM_FEE_BPS = 10; // 0.10% on removeBacking
    // Dynamic band on the long share T/Y: no surcharge inside 20%-60%, up to +1.00% at the edges.
    // Weekday oracle staleness limit (immutable in the factory). The RHNVDA feed went 3.5 h without
    // an update mid-session, so the old 2 h limit made every stock market revert `StalePrice`.
    uint256 internal constant WEEKDAY_STALENESS = 86400;
    uint16 internal constant BAND_LOW_BPS = 2000;
    uint16 internal constant BAND_HIGH_BPS = 6000;
    uint16 internal constant MAX_SURCHARGE_BPS = 100;

    function run() public {
        vm.startBroadcast();
        // `msg.sender` inside a script is the default sender, not the broadcaster.
        (, address deployer,) = vm.readCallers();
        FPoolsLens lens = new FPoolsLens();
        FPoolsTokenDeployer tokenDeployer = new FPoolsTokenDeployer();
        FPoolsOracleDeployer oracleDeployer = new FPoolsOracleDeployer();
        FPoolsRiskDeployer riskDeployer = new FPoolsRiskDeployer();
        FPoolsHookDeployer hookDeployer = new FPoolsHookDeployer();
        FPoolsHookMiner hookMiner = new FPoolsHookMiner();
        FPoolsFactory factory = new FPoolsFactory(
            FPoolsFactory.Init({
                poolManager: IPoolManager(POOL_MANAGER),
                quoteToken: QUOTE,
                poolFee: POOL_FEE,
                tickSpacing: TICK_SPACING,
                hookFees: FPoolsFactory.HookFees({
                    swapFeeBps: SWAP_FEE_BPS,
                    protocolFeeBps: PROTOCOL_FEE_BPS,
                    mintFeeBps: MINT_FEE_BPS,
                    redeemFeeBps: REDEEM_FEE_BPS,
                    bandLowBps: BAND_LOW_BPS,
                    bandHighBps: BAND_HIGH_BPS,
                    maxSurchargeBps: MAX_SURCHARGE_BPS
                }),
                owner: deployer,
                treasury: deployer,
                maxWeekdayStaleness: WEEKDAY_STALENESS,
                minTwapWindow: 1800
            }),
            FPoolsFactory.Satellites({
                token: tokenDeployer,
                oracle: oracleDeployer,
                risk: riskDeployer,
                hook: hookDeployer,
                miner: hookMiner
            }),
            _initialOracles()
        );
        vm.stopBroadcast();
        console2.log("FPoolsTokenDeployer:", address(tokenDeployer));
        console2.log("FPoolsOracleDeployer:", address(oracleDeployer));
        console2.log("FPoolsRiskDeployer:", address(riskDeployer));
        console2.log("FPoolsHookDeployer:", address(hookDeployer));
        console2.log("FPoolsHookMiner:", address(hookMiner));
        console2.log("FPoolsFactory:", address(factory));
        console2.log("PoolManager:", POOL_MANAGER);
        console2.log("Quote:", QUOTE);
        console2.log("FPoolsLens:", address(lens));
        console2.log("Factory owner / treasury:", deployer);
    }

    function _initialOracles() internal pure returns (address[] memory allowed) {
        allowed = new address[](3);
        allowed[0] = 0x4A1166a659A55625345e9515b32adECea5547C38; // RHTSLA/USD
        allowed[1] = 0x379EC4f7C378F34a1B47E4F3cbeBCbAC3E8E9F15; // RHNVDA/USD
        allowed[2] = 0x7A192E71564ec66eE0763e328a3Ac274942dE4e1; // PONS/USDG v3 TWAP
    }
}
