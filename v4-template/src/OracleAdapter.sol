// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IOracle} from "./IOracle.sol";

interface IAggregatorV3 {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @notice Robinhood token interface for oracle pause flag.
interface IOraclePausable {
    function oraclePaused() external view returns (bool);
}

/// @notice Chainlink price adapter. Scales the feed to 1e18. Does not apply uiMultiplier.
///
/// Production guards (pass address(0) / 0 to skip):
///   - tokenForPauseCheck: Robinhood token with oraclePaused() (blocks reads during corporate actions)
///   - sequencerFeed: Chainlink L2 Sequencer Uptime Feed (blocks reads when sequencer is down)
///   - maxWeekdayStaleness: tighter heartbeat Mon–Fri UTC; weekends use maxStaleness (24/5 feeds)
contract OracleAdapter is IOracle {
    error InvalidPrice();
    error StalePrice();
    error StaleRound();
    error OraclePaused();
    error SequencerDown();
    error SequencerGracePeriod();

    uint256 public constant SEQUENCER_GRACE_PERIOD = 1 hours;

    IAggregatorV3 public immutable feed;
    uint256 public immutable maxStaleness;
    uint256 public immutable maxWeekdayStaleness;
    address public immutable tokenForPauseCheck;
    IAggregatorV3 public immutable sequencerFeed;

    constructor(
        IAggregatorV3 feed_,
        uint256 maxStaleness_,
        address tokenForPauseCheck_,
        IAggregatorV3 sequencerFeed_,
        uint256 maxWeekdayStaleness_
    ) {
        feed = feed_;
        maxStaleness = maxStaleness_;
        maxWeekdayStaleness = maxWeekdayStaleness_;
        tokenForPauseCheck = tokenForPauseCheck_;
        sequencerFeed = sequencerFeed_;
    }

    function price() external view override returns (uint256) {
        // Guard: Robinhood oracle pause (corporate actions)
        if (tokenForPauseCheck != address(0)) {
            if (IOraclePausable(tokenForPauseCheck).oraclePaused()) revert OraclePaused();
        }

        // Guard: L2 sequencer uptime
        if (address(sequencerFeed) != address(0)) {
            (, int256 status,, uint256 startedAt,) = sequencerFeed.latestRoundData();
            if (status != 0) revert SequencerDown();
            if (block.timestamp - startedAt < SEQUENCER_GRACE_PERIOD) revert SequencerGracePeriod();
        }

        // Read feed
        (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredInRound) = feed.latestRoundData();
        if (answer <= 0) revert InvalidPrice();
        if (answeredInRound < roundId) revert StaleRound();
        if (block.timestamp - updatedAt > _stalenessLimit()) revert StalePrice();

        uint8 dec = feed.decimals();
        uint256 unsigned = uint256(answer);
        if (dec == 18) return unsigned;
        if (dec < 18) return unsigned * (10 ** (18 - dec));
        return unsigned / (10 ** (dec - 18));
    }

    /// @dev Weekends (Sat/Sun UTC) keep `maxStaleness` so a 24/5 feed can sit through
    /// the close. Weekdays use `maxWeekdayStaleness` when it is set and tighter.
    function _stalenessLimit() internal view returns (uint256) {
        if (maxWeekdayStaleness == 0) return maxStaleness;
        if (_isWeekendUtc()) return maxStaleness;
        return maxWeekdayStaleness < maxStaleness ? maxWeekdayStaleness : maxStaleness;
    }

    function _isWeekendUtc() internal view returns (bool) {
        // Unix epoch Thursday. (days + 4) % 7 → 0 = Sunday … 6 = Saturday.
        uint256 dow = (block.timestamp / 1 days + 4) % 7;
        return dow == 0 || dow == 6;
    }
}
