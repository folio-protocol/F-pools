// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {FPoolsFactory} from "../src/FPoolsFactory.sol";
import {FPoolsHook} from "../src/FPoolsHook.sol";

/// @notice Creates NVDAx5, TSLAx5 and PONSx5 through a deployed `FPoolsFactory` in one sweep.
///
///   FACTORY=0x... forge script script/CreateFPoolsMarket.s.sol --rpc-url <RPC>              (simulate)
///   FACTORY=0x... forge script script/CreateFPoolsMarket.s.sol --rpc-url <RPC> --broadcast  (send)
///
/// Optional env: `SALT_TAG` (string; change it to get a fresh set of addresses).
contract CreateFPoolsMarketScript is Script {
    address internal constant NVDA_FEED = 0x379EC4f7C378F34a1B47E4F3cbeBCbAC3E8E9F15;
    address internal constant NVDA_TOKEN = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
    address internal constant TSLA_FEED = 0x4A1166a659A55625345e9515b32adECea5547C38;
    address internal constant TSLA_TOKEN = 0x322F0929c4625eD5bAd873c95208D54E1c003b2d;
    address internal constant PONS_TOKEN = 0x39dBED3a2bd333467115dE45665cC57F813C4571;
    address internal constant PONS_TWAP_POOL = 0x7A192E71564ec66eE0763e328a3Ac274942dE4e1;

    uint256 internal constant MAX_LEVERAGE = 5e18;
    uint256 internal constant SIGMA = 0.6e18; // 60% annual reference volatility for the decay term
    uint256 internal constant STOCK_MAX_STALENESS = 259200; // 3 days: the feeds are 24/5

    FPoolsFactory internal factory;
    string internal tag;
    address internal deployer;

    function run() public {
        factory = FPoolsFactory(vm.envAddress("FACTORY"));
        tag = vm.envOr("SALT_TAG", string("fpools-1"));

        vm.startBroadcast();
        (, deployer,) = vm.readCallers();

        _stock("NVDAx5", "NVDA", NVDA_FEED, NVDA_TOKEN);
        _stock("TSLAx5", "TSLA", TSLA_FEED, TSLA_TOKEN);
        _crypto("PONSx5", "PONS");

        vm.stopBroadcast();
        console2.log("Markets in factory:", factory.poolCount());
    }

    function _stock(string memory name, string memory underlying, address feed, address token) internal {
        FPoolsFactory.StockParams memory p = FPoolsFactory.StockParams({
            name: name,
            symbol: name,
            underlying: underlying,
            chainlinkFeed: feed,
            tokenForPauseCheck: token,
            sequencerFeed: address(0),
            maxStaleness: STOCK_MAX_STALENESS,
            hookOwner: deployer,
            maxLeverage: MAX_LEVERAGE,
            sigmaWad: SIGMA
        });
        FPoolsFactory.Salts memory s = _salts(name);
        (bytes32 hookSalt, address predicted,,,) = factory.mineStock(p, s.synth, s.oracle, s.risk);
        s.hook = hookSalt;
        address hook = factory.createStock(p, s);
        require(hook == predicted, "hook address");
        _log(name, hook);
    }

    function _crypto(string memory name, string memory underlying) internal {
        FPoolsFactory.CryptoParams memory p = FPoolsFactory.CryptoParams({
            name: name,
            symbol: name,
            underlying: underlying,
            twapPool: PONS_TWAP_POOL,
            underlyingToken: PONS_TOKEN,
            twapWindow: 3600,
            minLiquidity: 1e17,
            hookOwner: deployer,
            maxLeverage: MAX_LEVERAGE,
            sigmaWad: SIGMA
        });
        FPoolsFactory.Salts memory s = _salts(name);
        (bytes32 hookSalt, address predicted,,,) = factory.mineCrypto(p, s.synth, s.oracle, s.risk);
        s.hook = hookSalt;
        address hook = factory.createCrypto(p, s);
        require(hook == predicted, "hook address");
        _log(name, hook);
    }

    function _salts(string memory name) internal view returns (FPoolsFactory.Salts memory s) {
        s.synth = keccak256(abi.encode(tag, name, "synth"));
        s.oracle = keccak256(abi.encode(tag, name, "oracle"));
        s.risk = keccak256(abi.encode(tag, name, "risk"));
    }

    function _log(string memory name, address hook) internal view {
        FPoolsFactory.PoolRecord memory rec = factory.getPool(hook);
        console2.log(name);
        console2.log("  hook: ", hook);
        console2.log("  synth:", rec.synth);
        console2.log("  oracle:", rec.oracle);
        console2.log("  risk: ", rec.risk);
        console2.log("  mark (WAD):", FPoolsHook(hook).markPrice());
    }
}
