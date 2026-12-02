// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {
    DataStreamsOracleAdapter,
    IStreamsFeeManager
} from "../src/DataStreamsOracleAdapter.sol";

/// @dev Returns the inner report bytes as "verified" data, like the real proxy does after sig checks.
contract MockStreamsVerifier {
    address public s_feeManager;
    bytes public lastParam;

    function setFeeManager(address fm) external {
        s_feeManager = fm;
    }

    function verify(bytes calldata payload, bytes calldata param) external payable returns (bytes memory) {
        lastParam = param;
        (, bytes memory reportData) = abi.decode(payload, (bytes32[3], bytes));
        return reportData;
    }
}

contract MockLink {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transferFrom(address f, address t, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[t] += a;
        return true;
    }
}

contract MockFeeManager {
    MockLink public link;
    uint256 public fee;

    constructor(MockLink l, uint256 f) {
        link = l;
        fee = f;
    }

    function i_linkAddress() external view returns (address) {
        return address(link);
    }

    function i_rewardManager() external pure returns (address) {
        return address(0xBEEF);
    }

    function getFeeAndReward(address, bytes memory, address)
        external
        view
        returns (IStreamsFeeManager.Asset memory a, IStreamsFeeManager.Asset memory b, uint256 d)
    {
        a = IStreamsFeeManager.Asset(address(link), fee);
        b = a;
        d = 0;
    }
}

contract DataStreamsOracleAdapterTest is Test {
    bytes32 constant FEED = bytes32(uint256(0x000b) << 240 | 0x1234);
    uint32 constant MAX_AGE = 120;

    MockStreamsVerifier verifier;
    DataStreamsOracleAdapter adapter;

    function setUp() public {
        vm.warp(1_800_000_000);
        verifier = new MockStreamsVerifier();
        adapter = new DataStreamsOracleAdapter(address(verifier), FEED, MAX_AGE, 18, false);
    }

    function _report(bytes32 feed, uint32 obs, int192 mid, uint32 status) internal view returns (bytes memory) {
        return _reportFull(feed, uint32(block.timestamp), obs, uint32(block.timestamp + 1 hours), mid, status);
    }

    function _reportFull(bytes32 feed, uint32 validFrom, uint32 obs, uint32 expires, int192 mid, uint32 status)
        internal
        pure
        returns (bytes memory)
    {
        bytes memory inner = abi.encode(
            DataStreamsOracleAdapter.ReportV11({
                feedId: feed,
                validFromTimestamp: validFrom,
                observationsTimestamp: obs,
                nativeFee: 0,
                linkFee: 0,
                expiresAt: expires,
                mid: mid,
                lastSeenTimestampNs: 0,
                bid: mid - mid / 1000,
                bidVolume: 0,
                ask: mid + mid / 1000,
                askVolume: 0,
                lastTradedPrice: mid,
                marketStatus: status
            })
        );
        bytes32[3] memory ctx;
        return abi.encode(ctx, inner);
    }

    function test_update_and_price() public {
        uint256 m = adapter.update(_report(FEED, uint32(block.timestamp), 180e18, 2));
        assertEq(m, 180e18);
        assertEq(adapter.price(), 180e18);
        (, uint32 at,, uint256 age, bool ok) = adapter.status();
        assertEq(at, uint32(block.timestamp));
        assertEq(age, 0);
        assertTrue(ok);
    }

    function test_price_revertsBeforeFirstUpdate() public {
        vm.expectRevert(DataStreamsOracleAdapter.NoPrice.selector);
        adapter.price();
    }

    function test_price_revertsWhenStale_boundaryInclusive() public {
        adapter.update(_report(FEED, uint32(block.timestamp), 180e18, 2));
        vm.warp(block.timestamp + MAX_AGE);
        assertEq(adapter.price(), 180e18);
        vm.warp(block.timestamp + 1);
        vm.expectRevert(DataStreamsOracleAdapter.StalePrice.selector);
        adapter.price();
    }

    function test_closedMarket_pricesRevert_butUpdateAccepted() public {
        adapter.update(_report(FEED, uint32(block.timestamp), 180e18, 5));
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.MarketNotTradable.selector, uint32(5)));
        adapter.price();
        (,,,, bool ok) = adapter.status();
        assertFalse(ok);
    }

    function test_unknownStatus_reverts() public {
        adapter.update(_report(FEED, uint32(block.timestamp), 180e18, 0));
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.MarketNotTradable.selector, uint32(0)));
        adapter.price();
    }

    function test_extendedHours_optIn() public {
        DataStreamsOracleAdapter ext = new DataStreamsOracleAdapter(address(verifier), FEED, MAX_AGE, 18, true);
        ext.update(_report(FEED, uint32(block.timestamp), 180e18, 4));
        assertEq(ext.price(), 180e18);
        // default adapter rejects the same status
        adapter.update(_report(FEED, uint32(block.timestamp), 180e18, 4));
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.MarketNotTradable.selector, uint32(4)));
        adapter.price();
    }

    function test_replayAndOlderRejected_stateUnchanged() public {
        vm.warp(block.timestamp + 100);
        uint32 t = uint32(block.timestamp);
        adapter.update(_report(FEED, t, 180e18, 2));
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.Replay.selector, t, t));
        adapter.update(_report(FEED, t, 181e18, 2));
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.Replay.selector, t - 1, t));
        adapter.update(_report(FEED, t - 1, 181e18, 2));
        assertEq(adapter.lastMidWad(), 180e18);
        // newer works
        vm.warp(block.timestamp + 1);
        adapter.update(_report(FEED, t + 1, 182e18, 2));
        assertEq(adapter.price(), 182e18);
    }

    function test_wrongFeed_reverts() public {
        bytes32 other = bytes32(uint256(0x000b) << 240 | 0x9999);
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.UnexpectedFeed.selector, other));
        adapter.update(_report(other, uint32(block.timestamp), 180e18, 2));
    }

    function test_wrongVersion_reverts() public {
        bytes32 v3 = bytes32(uint256(0x0003) << 240 | 0x1234);
        // version is read from the inner report's first two bytes (= feedId prefix)
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.UnsupportedReportVersion.selector, uint16(3)));
        adapter.update(_report(v3, uint32(block.timestamp), 180e18, 2));
    }

    function test_timeGuards() public {
        uint32 n = uint32(block.timestamp);
        // validFrom in future
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.ReportNotYetValid.selector, n + 1));
        adapter.update(_reportFull(FEED, n + 1, n, n + 100, 180e18, 2));
        // future observation
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.FutureReport.selector, n + 1));
        adapter.update(_reportFull(FEED, n, n + 1, n + 100, 180e18, 2));
        // too old by one second
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.StaleReport.selector, n - MAX_AGE - 1));
        adapter.update(_reportFull(FEED, n, n - MAX_AGE - 1, n + 100, 180e18, 2));
        // expired by one second
        vm.expectRevert(abi.encodeWithSelector(DataStreamsOracleAdapter.ExpiredReport.selector, n - 1));
        adapter.update(_reportFull(FEED, n, n, n - 1, 180e18, 2));
        // boundaries valid: age == MAX_AGE, expiresAt == now
        adapter.update(_reportFull(FEED, n, n - MAX_AGE, n, 180e18, 2));
    }

    function test_badPrice_reverts() public {
        vm.expectRevert(DataStreamsOracleAdapter.InvalidPrice.selector);
        adapter.update(_report(FEED, uint32(block.timestamp), 0, 2));
    }

    function test_decimalsScaling() public {
        DataStreamsOracleAdapter d8 = new DataStreamsOracleAdapter(address(verifier), FEED, MAX_AGE, 8, false);
        d8.update(_report(FEED, uint32(block.timestamp), 180e8 + 1e6, 2));
        assertEq(d8.price(), (180e8 + 1e6) * 1e10);
    }

    function test_constructor_rejectsNonV11Feed() public {
        vm.expectRevert(DataStreamsOracleAdapter.BadConfig.selector);
        new DataStreamsOracleAdapter(address(verifier), bytes32(uint256(0x0003) << 240), MAX_AGE, 18, false);
    }

    function test_feePath_pullsLinkFromRelayer() public {
        MockLink link = new MockLink();
        MockFeeManager fm = new MockFeeManager(link, 5e17);
        verifier.setFeeManager(address(fm));
        address relayer = address(0xA11CE);
        link.mint(relayer, 1e18);
        vm.startPrank(relayer);
        link.approve(address(adapter), 5e17);
        adapter.update(_report(FEED, uint32(block.timestamp), 180e18, 2));
        vm.stopPrank();
        assertEq(link.balanceOf(relayer), 5e17);
        assertEq(link.allowance(address(adapter), address(0xBEEF)), 5e17);
        assertEq(verifier.lastParam(), abi.encode(address(link)));
    }

    function test_feePath_failsWithoutApproval() public {
        MockLink link = new MockLink();
        verifier.setFeeManager(address(new MockFeeManager(link, 5e17)));
        vm.expectRevert();
        adapter.update(_report(FEED, uint32(block.timestamp), 180e18, 2));
    }

    function test_noFeeManager_emptyParam() public {
        adapter.update(_report(FEED, uint32(block.timestamp), 180e18, 2));
        assertEq(verifier.lastParam().length, 0);
    }
}
