// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IOracle} from "./IOracle.sol";

interface IVerifierProxy {
    function verify(bytes calldata payload, bytes calldata parameterPayload)
        external
        payable
        returns (bytes memory verifierResponse);

    function s_feeManager() external view returns (address);
}

interface IStreamsFeeManager {
    struct Asset {
        address assetAddress;
        uint256 amount;
    }

    function getFeeAndReward(address subscriber, bytes memory unverifiedReport, address quoteAddress)
        external
        returns (Asset memory fee, Asset memory reward, uint256 discount);

    function i_linkAddress() external view returns (address);
    function i_rewardManager() external view returns (address);
}

interface IERC20Min {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

/// @notice Chainlink Data Streams (v11 RWA Advanced) price adapter.
///
/// Anyone may call `update(fullReport)` with a signed Streams report. The report is verified
/// on-chain by the Chainlink VerifierProxy; the adapter caches the verified mid price and
/// market status. `price()` is a cheap view that reverts unless the cache is fresh and the
/// market is tradable, so the hook's existing stale-oracle handling applies unchanged
/// (`removeBacking` falls back to the last fresh mark).
///
/// Trust boundary: the verifier proxy. The relayer is untrusted; it can only submit reports
/// Chainlink's DON signed, and replay protection only moves forward.
///
/// Fees: if the verifier proxy has a fee manager the LINK fee is pulled from `msg.sender`
/// (the relayer must approve LINK to this adapter). Nothing is ever held by the adapter.
contract DataStreamsOracleAdapter is IOracle {
    // ---- errors ----
    error ZeroAddress();
    error BadConfig();
    error MalformedReport();
    error UnsupportedReportVersion(uint16 version);
    error UnexpectedFeed(bytes32 actual);
    error ReportNotYetValid(uint32 validFrom);
    error FutureReport(uint32 observationsTimestamp);
    error StaleReport(uint32 observationsTimestamp);
    error ExpiredReport(uint32 expiresAt);
    error Replay(uint32 observationsTimestamp, uint32 lastObservationsTimestamp);
    error InvalidPrice();
    error NoPrice();
    error StalePrice();
    error MarketNotTradable(uint32 marketStatus);
    error FeeTransferFailed();

    // ---- v11 market status (see Chainlink "Handling market events (v11)") ----
    uint32 internal constant STATUS_UNKNOWN = 0;
    uint32 internal constant STATUS_PRE_MARKET = 1;
    uint32 internal constant STATUS_REGULAR = 2;
    uint32 internal constant STATUS_POST_MARKET = 3;
    uint32 internal constant STATUS_OVERNIGHT = 4;
    uint32 internal constant STATUS_CLOSED = 5;

    /// @dev Stream version is encoded in the first two bytes of the feed ID.
    uint16 internal constant REPORT_VERSION = 11;

    struct ReportV11 {
        bytes32 feedId;
        uint32 validFromTimestamp;
        uint32 observationsTimestamp;
        uint192 nativeFee;
        uint192 linkFee;
        uint32 expiresAt;
        int192 mid;
        uint64 lastSeenTimestampNs;
        int192 bid;
        int192 bidVolume;
        int192 ask;
        int192 askVolume;
        int192 lastTradedPrice;
        uint32 marketStatus;
    }

    IVerifierProxy public immutable verifierProxy;
    bytes32 public immutable feedId;
    /// @notice Max age (seconds) of the cached observation for `price()` to be served.
    uint32 public immutable maxReportAge;
    /// @notice Decimals of the stream's `mid` (18 for Chainlink RWA streams; verify per stream).
    uint8 public immutable priceDecimals;
    /// @notice If true, pre/post-market and overnight sessions (status 1/3/4) are tradable.
    bool public immutable allowExtendedHours;

    uint32 public lastObservationsTimestamp;
    uint32 public lastMarketStatus;
    uint256 public lastMidWad;
    uint256 public lastBidWad;
    uint256 public lastAskWad;

    event PriceUpdated(uint32 indexed observationsTimestamp, uint256 midWad, uint32 marketStatus, address relayer);

    constructor(
        address verifierProxy_,
        bytes32 feedId_,
        uint32 maxReportAge_,
        uint8 priceDecimals_,
        bool allowExtendedHours_
    ) {
        if (verifierProxy_ == address(0)) revert ZeroAddress();
        if (maxReportAge_ == 0 || priceDecimals_ > 36) revert BadConfig();
        if (uint16(bytes2(feedId_)) != REPORT_VERSION) revert BadConfig();
        verifierProxy = IVerifierProxy(verifierProxy_);
        feedId = feedId_;
        maxReportAge = maxReportAge_;
        priceDecimals = priceDecimals_;
        allowExtendedHours = allowExtendedHours_;
    }

    // ------------------------------------------------------------------
    // Update (permissionless)
    // ------------------------------------------------------------------

    /// @notice Verify a Streams `full_report` and cache its mid price and market status.
    function update(bytes calldata fullReport) external returns (uint256 midWad) {
        (, bytes memory reportData) = abi.decode(fullReport, (bytes32[3], bytes));
        if (reportData.length < 2) revert MalformedReport();
        uint16 version = (uint16(uint8(reportData[0])) << 8) | uint16(uint8(reportData[1]));
        if (version != REPORT_VERSION) revert UnsupportedReportVersion(version);

        bytes memory parameterPayload = _payFee(reportData);
        bytes memory verified = verifierProxy.verify(fullReport, parameterPayload);
        ReportV11 memory r = abi.decode(verified, (ReportV11));

        if (r.feedId != feedId) revert UnexpectedFeed(r.feedId);
        if (r.validFromTimestamp > block.timestamp) revert ReportNotYetValid(r.validFromTimestamp);
        if (r.observationsTimestamp > block.timestamp) revert FutureReport(r.observationsTimestamp);
        if (uint256(r.observationsTimestamp) + maxReportAge < block.timestamp) {
            revert StaleReport(r.observationsTimestamp);
        }
        if (r.expiresAt < block.timestamp) revert ExpiredReport(r.expiresAt);
        if (r.observationsTimestamp <= lastObservationsTimestamp) {
            revert Replay(r.observationsTimestamp, lastObservationsTimestamp);
        }
        if (r.mid <= 0 || r.bid <= 0 || r.ask <= 0 || r.bid > r.mid || r.mid > r.ask) revert InvalidPrice();

        midWad = _toWad(uint256(uint192(r.mid)));
        lastObservationsTimestamp = r.observationsTimestamp;
        lastMarketStatus = r.marketStatus;
        lastMidWad = midWad;
        lastBidWad = _toWad(uint256(uint192(r.bid)));
        lastAskWad = _toWad(uint256(uint192(r.ask)));

        emit PriceUpdated(r.observationsTimestamp, midWad, r.marketStatus, msg.sender);
    }

    // ------------------------------------------------------------------
    // IOracle
    // ------------------------------------------------------------------

    /// @notice Mid price in WAD. Reverts if never updated, stale, or the market is not tradable.
    function price() external view override returns (uint256) {
        if (lastMidWad == 0) revert NoPrice();
        if (block.timestamp > uint256(lastObservationsTimestamp) + maxReportAge) revert StalePrice();
        if (!_tradable(lastMarketStatus)) revert MarketNotTradable(lastMarketStatus);
        return lastMidWad;
    }

    /// @notice Frontend helper: cache state without reverting.
    function status()
        external
        view
        returns (uint256 midWad, uint32 observedAt, uint32 marketStatus, uint256 ageSeconds, bool tradable)
    {
        midWad = lastMidWad;
        observedAt = lastObservationsTimestamp;
        marketStatus = lastMarketStatus;
        ageSeconds = observedAt == 0 ? type(uint256).max : block.timestamp - observedAt;
        tradable = midWad != 0 && ageSeconds <= maxReportAge && _tradable(marketStatus);
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    function _tradable(uint32 s) internal view returns (bool) {
        if (s == STATUS_REGULAR) return true;
        if (allowExtendedHours && (s == STATUS_PRE_MARKET || s == STATUS_POST_MARKET || s == STATUS_OVERNIGHT)) {
            return true;
        }
        return false; // Unknown, Closed, anything undefined
    }

    function _toWad(uint256 v) internal view returns (uint256) {
        uint8 d = priceDecimals;
        if (d == 18) return v;
        if (d < 18) return v * 10 ** (18 - d);
        return v / 10 ** (d - 18);
    }

    /// @dev Quote the LINK fee (if a fee manager is active), pull it from the caller and approve
    /// the reward manager. Returns the `parameterPayload` for `verify`.
    function _payFee(bytes memory reportData) internal returns (bytes memory) {
        address fm = verifierProxy.s_feeManager();
        if (fm == address(0)) return "";
        IStreamsFeeManager feeManager = IStreamsFeeManager(fm);
        address feeToken = feeManager.i_linkAddress();
        (IStreamsFeeManager.Asset memory fee,,) = feeManager.getFeeAndReward(address(this), reportData, feeToken);
        if (fee.amount != 0) {
            if (!IERC20Min(feeToken).transferFrom(msg.sender, address(this), fee.amount)) revert FeeTransferFailed();
            if (!IERC20Min(feeToken).approve(feeManager.i_rewardManager(), fee.amount)) revert FeeTransferFailed();
        }
        return abi.encode(feeToken);
    }
}
