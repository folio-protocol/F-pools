// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";

import {BaseTest} from "./utils/BaseTest.sol";
import {MockNvdaFeed} from "./mocks/MockNvdaFeed.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {FPoolsFactory} from "../src/FPoolsFactory.sol";
import {FPoolsHook} from "../src/FPoolsHook.sol";
import {FPoolsProtocol} from "../src/FPoolsProtocol.sol";
import {FPoolsLens} from "../src/FPoolsLens.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {FPoolsToken} from "../src/FPoolsToken.sol";
import {FPoolsHookFlags} from "../src/FPoolsHookFlags.sol";
import {
    FPoolsTokenDeployer,
    FPoolsOracleDeployer,
    FPoolsRiskDeployer,
    FPoolsHookDeployer,
    FPoolsHookMiner
} from "../src/FPoolsDeployers.sol";

contract FPoolsFactoryTest is BaseTest {
    uint256 internal constant EIP170 = 24_576;
    address internal constant TREASURY = address(0x7EA);

    FPoolsFactory internal factory;
    FPoolsTokenDeployer internal tokenDeployer;
    FPoolsOracleDeployer internal oracleDeployer;
    FPoolsRiskDeployer internal riskDeployer;
    FPoolsHookDeployer internal hookDeployer;
    FPoolsHookMiner internal hookMiner;
    MockNvdaFeed internal feed;
    MockERC20 internal quoteToken;

    function setUp() public {
        deployArtifactsAndLabel();
        quoteToken = deployToken();
        feed = new MockNvdaFeed();
        tokenDeployer = new FPoolsTokenDeployer();
        oracleDeployer = new FPoolsOracleDeployer();
        riskDeployer = new FPoolsRiskDeployer();
        hookDeployer = new FPoolsHookDeployer();
        hookMiner = new FPoolsHookMiner();
        factory = new FPoolsFactory(
            FPoolsFactory.Init({
                poolManager: poolManager,
                quoteToken: address(quoteToken),
                poolFee: 3000,
                tickSpacing: 60,
                hookFees: FPoolsFactory.HookFees({
                    swapFeeBps: 30, protocolFeeBps: 5000, mintFeeBps: 10, redeemFeeBps: 10, bandLowBps: 0, bandHighBps: 0, maxSurchargeBps: 0
                }),
                owner: address(this),
                treasury: TREASURY,
                maxWeekdayStaleness: 0,
                minTwapWindow: 1800
            }),
            FPoolsFactory.Satellites({
                token: tokenDeployer,
                oracle: oracleDeployer,
                risk: riskDeployer,
                hook: hookDeployer,
                miner: hookMiner
            }),
            _allowed(address(feed))
        );
    }

    function _allowed(address oracle) internal pure returns (address[] memory a) {
        a = new address[](1);
        a[0] = oracle;
    }

    function test_deployedSizesUnderEip170() public view {
        assertLt(address(factory).code.length, EIP170);
        assertLt(address(tokenDeployer).code.length, EIP170);
        assertLt(address(oracleDeployer).code.length, EIP170);
        assertLt(address(riskDeployer).code.length, EIP170);
        assertLt(address(hookDeployer).code.length, EIP170);
        assertLt(address(hookMiner).code.length, EIP170);
    }

    function test_createStock_registersAndWires() public {
        FPoolsFactory.StockParams memory p = FPoolsFactory.StockParams({
            name: "HOODx5",
            symbol: "HOODx5",
            underlying: "HOOD",
            chainlinkFeed: address(feed),
            tokenForPauseCheck: address(0),
            sequencerFeed: address(0),
            maxStaleness: 3 days,
            hookOwner: address(this),
            maxLeverage: 5e18, sigmaWad: 0
        });
        bytes32 synthSalt = keccak256("synth");
        bytes32 oracleSalt = keccak256("oracle");
        bytes32 riskSalt = keccak256("risk");

        (bytes32 hookSalt, address predictedHook, address predictedSynth,,) =
            factory.mineStock(p, synthSalt, oracleSalt, riskSalt);

        assertEq(
            uint160(predictedHook) & uint160(Hooks.ALL_HOOK_MASK),
            uint160(FPoolsHookFlags.permissionFlags())
        );

        address hook = factory.createStock(
            p,
            FPoolsFactory.Salts({synth: synthSalt, oracle: oracleSalt, risk: riskSalt, hook: hookSalt})
        );
        assertEq(hook, predictedHook);
        assertEq(factory.poolCount(), 1);

        FPoolsFactory.PoolRecord memory rec = factory.getPool(hook);
        assertEq(rec.synth, predictedSynth);
        assertEq(rec.creator, address(this));
        assertEq(rec.symbol, "HOODx5");
        assertEq(uint8(rec.oracleKind), uint8(FPoolsFactory.OracleKind.Stock));

        FPoolsHook deployed = FPoolsHook(hook);
        assertEq(deployed.risk().maxLeverage(), 5e18, "L_max from constructor");
        assertEq(address(deployed.synth()), predictedSynth);
        (uint256 px,,,,) = new FPoolsLens().poolHealth(deployed);
        assertGt(px, 0);

        // The hook belongs to the address named at create time, with fees from the factory.
        assertEq(deployed.owner(), address(this), "hook owner = hookOwner param");
        assertEq(deployed.protocolTreasury(), TREASURY, "treasury comes from the factory");
        assertEq(deployed.protocol(), address(factory), "factory is the protocol");
        assertEq(deployed.swapFeeBps(), 30);
        assertEq(deployed.protocolFeeBps(), 5000);
        assertEq(deployed.mintFeeBps(), 10);
        assertEq(deployed.redeemFeeBps(), 10);

        FPoolsToken synthToken = FPoolsToken(rec.synth);
        assertEq(synthToken.minter(), hook);
        assertEq(synthToken.owner(), address(0), "synth owner renounced");

        quoteToken.approve(hook, 100e18);
        uint256 shares = deployed.addBacking(100e18);
        assertGt(shares, 0);
    }

    function test_createStock_badHookSaltReverts() public {
        FPoolsFactory.StockParams memory p = FPoolsFactory.StockParams({
            name: "HOODx5",
            symbol: "HOODx5",
            underlying: "HOOD",
            chainlinkFeed: address(feed),
            tokenForPauseCheck: address(0),
            sequencerFeed: address(0),
            maxStaleness: 3 days,
            hookOwner: address(this),
            maxLeverage: 5e18, sigmaWad: 0
        });
        vm.expectPartialRevert(Hooks.HookAddressNotValid.selector);
        factory.createStock(
            p,
            FPoolsFactory.Salts({
                synth: keccak256("s"),
                oracle: keccak256("o"),
                risk: keccak256("r"),
                hook: bytes32(uint256(1))
            })
        );
    }

    function test_createStock_zeroLeverageReverts() public {
        FPoolsFactory.StockParams memory p = FPoolsFactory.StockParams({
            name: "HOODx5",
            symbol: "HOODx5",
            underlying: "HOOD",
            chainlinkFeed: address(feed),
            tokenForPauseCheck: address(0),
            sequencerFeed: address(0),
            maxStaleness: 3 days,
            hookOwner: address(this),
            maxLeverage: 0, sigmaWad: 0
        });
        vm.expectRevert(FPoolsFactory.BadLeverage.selector);
        factory.mineStock(p, 0, 0, 0);
    }

    function test_createStock_emptyNameReverts() public {
        FPoolsFactory.StockParams memory p = FPoolsFactory.StockParams({
            name: "",
            symbol: "X",
            underlying: "X",
            chainlinkFeed: address(feed),
            tokenForPauseCheck: address(0),
            sequencerFeed: address(0),
            maxStaleness: 3 days,
            hookOwner: address(this),
            maxLeverage: 5e18, sigmaWad: 0
        });
        vm.expectRevert(FPoolsFactory.BadName.selector);
        factory.mineStock(p, 0, 0, 0);
    }

    function test_createStock_rejectsUnlistedFeed() public {
        MockNvdaFeed other = new MockNvdaFeed();
        FPoolsFactory.StockParams memory p = FPoolsFactory.StockParams({
            name: "FAKEx5",
            symbol: "FAKEx5",
            underlying: "FAKE",
            chainlinkFeed: address(other),
            tokenForPauseCheck: address(0),
            sequencerFeed: address(0),
            maxStaleness: 3 days,
            hookOwner: address(this),
            maxLeverage: 5e18, sigmaWad: 0
        });
        vm.expectRevert(FPoolsFactory.OracleNotAllowed.selector);
        factory.mineStock(p, 0, 0, 0);
    }

    function test_addAllowedOracle_thenMine() public {
        MockNvdaFeed other = new MockNvdaFeed();
        factory.addAllowedOracle(address(other));
        assertTrue(factory.allowedOracle(address(other)));

        FPoolsFactory.StockParams memory p = FPoolsFactory.StockParams({
            name: "HOODx5",
            symbol: "HOODx5",
            underlying: "HOOD",
            chainlinkFeed: address(other),
            tokenForPauseCheck: address(0),
            sequencerFeed: address(0),
            maxStaleness: 3 days,
            hookOwner: address(this),
            maxLeverage: 5e18, sigmaWad: 0
        });
        (bytes32 hookSalt,,,,) = factory.mineStock(p, keccak256("s2"), keccak256("o2"), keccak256("r2"));
        address hook = factory.createStock(
            p,
            FPoolsFactory.Salts({synth: keccak256("s2"), oracle: keccak256("o2"), risk: keccak256("r2"), hook: hookSalt})
        );
        assertTrue(hook != address(0));
    }

    function test_addAllowedOracle_onlyOwner() public {
        vm.prank(address(0xBAD));
        vm.expectRevert();
        factory.addAllowedOracle(address(0xFEED));
    }

    function test_mineCrypto_rejectsShortWindow() public {
        FPoolsFactory.CryptoParams memory p = FPoolsFactory.CryptoParams({
            name: "PONSx5",
            symbol: "PONSx5",
            underlying: "PONS",
            twapPool: address(1),
            underlyingToken: address(2),
            twapWindow: 60,
            minLiquidity: 1,
            hookOwner: address(this),
            maxLeverage: 5e18, sigmaWad: 0
        });
        vm.expectRevert(FPoolsFactory.TwapWindowTooShort.selector);
        factory.mineCrypto(p, 0, 0, 0);
    }

    // ─── permissionless creation switch, central treasury, lens ─────

    function _stock(address hookOwner, string memory sym) internal view returns (FPoolsFactory.StockParams memory) {
        return FPoolsFactory.StockParams({
            name: sym,
            symbol: sym,
            underlying: "HOOD",
            chainlinkFeed: address(feed),
            tokenForPauseCheck: address(0),
            sequencerFeed: address(0),
            maxStaleness: 3 days,
            hookOwner: hookOwner,
            maxLeverage: 5e18,
            sigmaWad: 0
        });
    }

    function _create(FPoolsFactory.StockParams memory p, bytes32 tag) internal returns (address) {
        bytes32 a = keccak256(abi.encode(tag, "s"));
        bytes32 b = keccak256(abi.encode(tag, "o"));
        bytes32 c = keccak256(abi.encode(tag, "r"));
        (bytes32 hookSalt,,,,) = factory.mineStock(p, a, b, c);
        return factory.createStock(p, FPoolsFactory.Salts({synth: a, oracle: b, risk: c, hook: hookSalt}));
    }

    function test_creation_isPermissionlessByDefault() public {
        assertTrue(factory.creationEnabled());
        address alice = address(0xA11CE);
        vm.startPrank(alice);
        address hook = _create(_stock(alice, "AAx5"), "alice");
        vm.stopPrank();
        assertEq(FPoolsHook(hook).owner(), alice, "creator's chosen wallet owns the hook");
        assertEq(factory.getPool(hook).creator, alice);
    }

    function test_creationSwitch_stopsAndResumes() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        factory.setCreationEnabled(false);

        factory.setCreationEnabled(false);
        assertFalse(factory.creationEnabled());

        FPoolsFactory.StockParams memory p = _stock(address(this), "BBx5");
        bytes32 a = keccak256("s1");
        bytes32 b = keccak256("o1");
        bytes32 c = keccak256("r1");
        (bytes32 hookSalt,,,,) = factory.mineStock(p, a, b, c);
        vm.expectRevert(FPoolsFactory.CreationDisabled.selector);
        factory.createStock(p, FPoolsFactory.Salts({synth: a, oracle: b, risk: c, hook: hookSalt}));
        assertEq(factory.poolCount(), 0);

        factory.setCreationEnabled(true);
        _create(p, "resume");
        assertEq(factory.poolCount(), 1, "reversible");
    }

    function test_creationSwitch_doesNotTouchExistingMarkets() public {
        address hook = _create(_stock(address(this), "CCx5"), "keep");
        factory.setCreationEnabled(false);
        quoteToken.approve(hook, 100e18);
        assertGt(FPoolsHook(hook).addBacking(100e18), 0, "existing market keeps working");
    }

    function test_treasury_isCentral() public {
        address h1 = _create(_stock(address(this), "DDx5"), "t1");
        address h2 = _create(_stock(address(this), "EEx5"), "t2");
        assertEq(FPoolsHook(h1).protocolTreasury(), TREASURY);

        factory.setTreasury(address(0xFEE));
        assertEq(FPoolsHook(h1).protocolTreasury(), address(0xFEE), "one change moves every market");
        assertEq(FPoolsHook(h2).protocolTreasury(), address(0xFEE));

        // Hook owners have no say over the treasury.
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        factory.setTreasury(address(0xBAD));
    }

    function test_collectAll_throughFactory() public {
        address h1 = _create(_stock(address(this), "FFx5"), "c1");
        quoteToken.approve(h1, 2_000e18);
        FPoolsHook(h1).addBacking(1_000e18); // genesis deposit is fee-free
        FPoolsHook(h1).addBacking(1_000e18); // second deposit pays the mint fee to the protocol
        uint256 pending = FPoolsHook(h1).accruedProtocolFees();
        address[] memory hooks = new address[](1);
        hooks[0] = h1;
        assertEq(factory.collectAll(hooks), pending);
        assertEq(quoteToken.balanceOf(TREASURY), pending);
    }

    function test_lens_registryAggregates() public {
        FPoolsLens lens = new FPoolsLens();
        address h1 = _create(_stock(address(this), "GGx5"), "l1");
        address h2 = _create(_stock(address(this), "HHx5"), "l2");

        (address treasury, bool enabled, uint256 count) = lens.protocolOverview(factory);
        assertEq(treasury, TREASURY);
        assertTrue(enabled);
        assertEq(count, 2);

        FPoolsLens.Snapshot[] memory page = lens.snapshots(factory, 0, 10);
        assertEq(page.length, 2);
        assertEq(page[0].hook, h1);
        assertEq(page[1].hook, h2);
        assertEq(page[0].owner, address(this));
        assertEq(page[0].maxLeverage, 5e18);
        assertTrue(page[0].oracleLive);

        assertEq(lens.snapshots(factory, 1, 10).length, 1, "offset");
        assertEq(lens.snapshots(factory, 5, 10).length, 0, "past the end");
        assertEq(lens.snapshots(factory, 0, 1).length, 1, "limit");
        assertEq(lens.pendingProtocolFees(factory, 0, 10), 0);
    }
}
