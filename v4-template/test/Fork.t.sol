// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";

import {OracleAdapter, IAggregatorV3} from "../src/OracleAdapter.sol";

/// @notice Interface for Robinhood token's oracle-pause and multiplier functions.
interface IRobinhoodToken {
    function oraclePaused() external view returns (bool);
    function uiMultiplier() external view returns (uint256);
    function symbol() external view returns (string memory);
}

/// @notice Fork test against live Robinhood Chain Chainlink feed.
/// Run: forge test --fork-url <RPC> --match-contract ForkTest -vvv
contract ForkTest is Test {
    // Robinhood Chain mainnet addresses
    address constant RHNVDA_FEED = 0x379EC4f7C378F34a1B47E4F3cbeBCbAC3E8E9F15;
    address constant RHNVDA_TOKEN = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;

    IAggregatorV3 internal feed;
    IRobinhoodToken internal nvdaToken;

    function setUp() public {
        feed = IAggregatorV3(RHNVDA_FEED);
        nvdaToken = IRobinhoodToken(RHNVDA_TOKEN);
    }

    // ─── Raw feed checks ────────────────────────────────────────────

    function test_feedReturnsValidPrice() public view {
        (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredInRound) = feed.latestRoundData();

        console2.log("roundId:", roundId);
        console2.log("answer (raw):", answer);
        console2.log("updatedAt:", updatedAt);
        console2.log("answeredInRound:", answeredInRound);
        console2.log("block.timestamp:", block.timestamp);
        console2.log("age (seconds):", block.timestamp - updatedAt);

        assertTrue(answer > 0, "answer must be positive");
        assertTrue(roundId > 0, "roundId must be positive");
        assertTrue(answeredInRound >= roundId, "round must be complete");
        assertTrue(updatedAt > 0, "updatedAt must be set");
    }

    function test_feedDecimals() public view {
        uint8 dec = feed.decimals();
        console2.log("feed decimals:", dec);
        assertEq(dec, 8, "Robinhood feeds use 8 decimals");
    }

    function test_feedPriceInSaneRange() public view {
        (, int256 answer,,,) = feed.latestRoundData();
        uint8 dec = feed.decimals();

        uint256 priceUsd = uint256(answer) / (10 ** dec);
        console2.log("NVDA price (USD, whole):", priceUsd);

        // NVDA should be between $10 and $10,000 for any sane market
        assertTrue(priceUsd >= 10, "NVDA price too low");
        assertTrue(priceUsd <= 10_000, "NVDA price too high");
    }

    // ─── Token contract checks ──────────────────────────────────────

    function test_tokenSymbol() public view {
        string memory sym = nvdaToken.symbol();
        console2.log("token symbol:", sym);
    }

    function test_uiMultiplier() public view {
        uint256 mult = nvdaToken.uiMultiplier();
        console2.log("uiMultiplier (raw 1e18):", mult);
        console2.log("uiMultiplier (human):", mult / 1e15, "/ 1000");

        // Multiplier should be >= 1e18 (starts at 1.0, only increases from dividends)
        assertTrue(mult >= 1e18, "multiplier must be >= 1.0");
        // Shouldn't be absurdly high unless there's been a massive split
        assertTrue(mult < 100e18, "multiplier sanity check");
    }

    function test_oraclePausedFlag() public view {
        bool paused = nvdaToken.oraclePaused();
        console2.log("oraclePaused:", paused);
        // We just log it — it could be either true or false depending on timing
    }

    // ─── OracleAdapter integration ──────────────────────────────────

    function test_oracleAdapterReadsLiveFeed() public {
        // Use 3 days staleness for fork test (feed is 24/5, could be weekend)
        OracleAdapter oracle = new OracleAdapter(feed, 3 days, RHNVDA_TOKEN, IAggregatorV3(address(0)), 0);

        uint256 p = oracle.price();
        console2.log("OracleAdapter.price() [1e18]:", p);

        // Should be a reasonable NVDA price in 1e18
        // e.g. $200 NVDA = 200e18
        assertTrue(p >= 10e18, "price too low");
        assertTrue(p <= 10_000e18, "price too high");
    }

    function test_oracleAdapterScalingMatchesRaw() public {
        OracleAdapter oracle = new OracleAdapter(feed, 3 days, RHNVDA_TOKEN, IAggregatorV3(address(0)), 0);

        (, int256 rawAnswer,,,) = feed.latestRoundData();
        uint256 adapterPrice = oracle.price();

        // Raw is 8 decimals, adapter scales to 18 decimals
        // So adapterPrice should equal rawAnswer * 1e10
        uint256 expected = uint256(rawAnswer) * 1e10;
        assertEq(adapterPrice, expected, "adapter scaling must match raw * 1e10");
    }

    // ─── Address existence checks ───────────────────────────────────

    function test_poolManagerExists() public view {
        uint256 codeSize;
        address pm = POOL_MANAGER;
        assembly {
            codeSize := extcodesize(pm)
        }
        console2.log("PoolManager code size:", codeSize);
        assertTrue(codeSize > 0, "PoolManager must have code");
    }

    function test_usdgExists() public view {
        uint256 codeSize;
        address u = USDG;
        assembly {
            codeSize := extcodesize(u)
        }
        console2.log("USDG code size:", codeSize);
        assertTrue(codeSize > 0, "USDG must have code");
    }
}
