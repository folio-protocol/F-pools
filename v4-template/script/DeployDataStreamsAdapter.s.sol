// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {DataStreamsOracleAdapter} from "../src/DataStreamsOracleAdapter.sol";

/// @notice Deploys one DataStreamsOracleAdapter (one per stream / market).
///
/// Env:
///   STREAMS_VERIFIER_PROXY  verifier proxy for the target chain (Robinhood testnet 46630 per Chainlink
///                           supported-networks: 0x72790f9eB82db492a7DDb6d2af22A270Dcc3Db64 -- re-check)
///   STREAMS_FEED_ID         bytes32 v11 stream ID
///   STREAMS_MAX_REPORT_AGE  seconds (default 120)
///   STREAMS_PRICE_DECIMALS  decimals of `mid` (default 18)
///   STREAMS_ALLOW_EXTENDED  true to trade pre/post/overnight sessions (default false)
///
///   forge script script/DeployDataStreamsAdapter.s.sol --rpc-url $RH_TESTNET_RPC_URL \
///     --account <keystore> --broadcast
contract DeployDataStreamsAdapterScript is Script {
    function run() external returns (DataStreamsOracleAdapter adapter) {
        address verifier = vm.envAddress("STREAMS_VERIFIER_PROXY");
        bytes32 feedId = vm.envBytes32("STREAMS_FEED_ID");
        uint32 maxAge = uint32(vm.envOr("STREAMS_MAX_REPORT_AGE", uint256(120)));
        uint8 dec = uint8(vm.envOr("STREAMS_PRICE_DECIMALS", uint256(18)));
        bool ext = vm.envOr("STREAMS_ALLOW_EXTENDED", false);

        require(verifier.code.length != 0, "verifier proxy has no code on this chain");

        vm.startBroadcast();
        adapter = new DataStreamsOracleAdapter(verifier, feedId, maxAge, dec, ext);
        vm.stopBroadcast();

        console2.log("chainId", block.chainid);
        console2.log("DataStreamsOracleAdapter", address(adapter));
        console2.log("ADAPTERS entry for relayer:");
        console2.logBytes32(feedId);
    }
}
