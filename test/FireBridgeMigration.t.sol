// SPDX-License-Identifier: LGPL-3.0-only
pragma solidity 0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FireBridge} from "../contracts/FireBridge.sol";
import {FireBridgeV2, IMigrationHub} from "../contracts/FireBridgeV2.sol";
import {FBTC} from "../contracts/FBTC.sol";
import {FeeModel} from "../contracts/FeeModel.sol";
import {ChainCode, Operation, Request, RequestLib, Status} from "../contracts/Common.sol";

contract TestFundingHub is IMigrationHub {
    address public immutable token;
    address public immutable fireBridge;
    uint256 public totalLiability;
    bool private rejectFunding;
    mapping(uint32 => uint256) public backing;

    constructor(address token_, address controller) {
        token = token_;
        fireBridge = controller;
    }

    function rejectLast() external {
        rejectFunding = true;
    }

    function registerMintedMigration(uint32 eid, bytes32, bytes32, uint256 amount, uint256 balanceBefore) external {
        require(msg.sender == fireBridge);
        require(!rejectFunding || eid != 30184, "last failed");
        totalLiability += amount;
        require(IERC20(token).balanceOf(address(this)) == balanceBefore + amount);
        backing[eid] = amount;
    }
}

contract FireBridgeMigrationTest is Test {
    using RequestLib for Request;

    address private constant USER = address(0x1234);
    bytes32 private constant DEPOSIT = bytes32(uint256(10));
    uint256 private constant AMOUNT = 1e8;
    FireBridge private bridge;
    FireBridgeV2 private v2;
    TestFundingHub private hub;
    FireBridgeV2.Opening[4] private batch;
    FBTC private fbtc;

    function setUp() public {
        vm.chainId(1);
        FireBridge implementation = new FireBridge(address(this), ChainCode.BTC);
        bridge = FireBridge(
            address(new ERC1967Proxy(address(implementation), abi.encodeCall(FireBridge.initialize, (address(this)))))
        );
        fbtc = new FBTC(address(this), address(bridge));
        bridge.setToken(address(fbtc));
        bridge.setMinter(address(this));
        bridge.addQualifiedUser(USER, "deposit", "withdraw");

        FeeModel fees = new FeeModel(address(this));
        FeeModel.FeeConfig memory config;
        config.maxFee = type(uint256).max;
        config.tiers = new FeeModel.FeeTier[](1);
        config.tiers[0].amountTier = type(uint224).max;
        fees.setDefaultFeeConfig(Operation.Mint, config);
        fees.setDefaultFeeConfig(Operation.Burn, config);
        fees.setDefaultFeeConfig(Operation.CrosschainRequest, config);
        bridge.setFeeModel(address(fees));

        hub = new TestFundingHub(address(fbtc), address(bridge));
        v2 = FireBridgeV2(address(bridge));
        uint32[4] memory eids = [uint32(30181), 30102, 30110, 30184];
        for (uint256 i; i < 4; ++i) {
            batch[i] = FireBridgeV2.Opening(eids[i], bytes32(i + 1), i * 100);
        }
    }

    function upgrade() private {
        FireBridgeV2 next = new FireBridgeV2(address(this), hub, 600);
        bridge.upgradeToAndCall(address(next), abi.encodeCall(FireBridgeV2.checkCutover, ()));
    }

    function testBtcRequestSurvivesUpgradeAndOpening() public {
        vm.prank(USER);
        (bytes32 h,) = bridge.addMintRequest(AMOUNT, DEPOSIT, 0);
        upgrade();
        assertEq(bridge.nonce(), 1);
        bridge.confirmMintRequest(h);
        assertEq(fbtc.balanceOf(USER), AMOUNT);
        vm.prank(USER);
        (bytes32 burn,) = bridge.addBurnRequest(AMOUNT);
        v2.migrateToOFT(DEPOSIT, batch);
        bridge.confirmBurnRequest(burn, DEPOSIT, 1);
        assertEq(uint8(bridge.getRequestByHash(burn).status), uint8(Status.Confirmed));
        assertFalse(bridge.paused());
        assertEq(fbtc.bridge(), address(bridge));
        assertTrue(v2.migrationCompleted());
        assertEq(fbtc.totalSupply(), 600);
        assertEq(fbtc.balanceOf(address(hub)), 600);
        assertEq(hub.backing(30184), 300);
        vm.expectRevert(FireBridgeV2.InvalidMigration.selector);
        v2.migrateToOFT(bytes32(uint256(2)), batch);
    }

    function testFinalRouteRevertsEntireBatch() public {
        upgrade();
        hub.rejectLast();
        vm.expectRevert(bytes("last failed"));
        v2.migrateToOFT(DEPOSIT, batch);
        assertFalse(v2.migrationCompleted());
        assertEq(hub.totalLiability(), 0);
        assertEq(fbtc.totalSupply(), 0);
        assertEq(hub.backing(30102), 0);
    }

    function testRejectMalformedBatchAndOverCap() public {
        upgrade();
        vm.expectRevert(FireBridgeV2.InvalidMigration.selector);
        v2.migrateToOFT(0, batch);
        batch[3].amount++;
        vm.expectRevert(FireBridgeV2.InvalidMigration.selector);
        v2.migrateToOFT(DEPOSIT, batch);
        batch[3].amount--;
        batch[3].eid = 30181;
        vm.expectRevert(FireBridgeV2.InvalidMigration.selector);
        v2.migrateToOFT(DEPOSIT, batch);
        batch[3].eid = 30184;
        batch[2].snapshotBlockHash = 0;
        vm.expectRevert(FireBridgeV2.InvalidMigration.selector);
        v2.migrateToOFT(DEPOSIT, batch);
        assertEq(fbtc.totalSupply(), 0);
    }

    function testOnlyEthereumOwnerWhileRunning() public {
        upgrade();
        vm.prank(USER);
        vm.expectRevert();
        v2.migrateToOFT(DEPOSIT, batch);
        bridge.pause();
        vm.expectRevert();
        v2.migrateToOFT(DEPOSIT, batch);
        bridge.unpause();
        vm.chainId(56);
        vm.expectRevert(FireBridgeV2.InvalidMigration.selector);
        v2.migrateToOFT(DEPOSIT, batch);
    }

    function testUpgradeRequiresEmptyDestinationsAndRejectsOldSelectors() public {
        bytes32[] memory routes = new bytes32[](1);
        routes[0] = bytes32(uint256(56));
        bridge.addDstChains(routes);
        FireBridgeV2 next = new FireBridgeV2(address(this), hub, 600);
        vm.expectRevert(FireBridgeV2.InvalidMigration.selector);
        bridge.upgradeToAndCall(address(next), abi.encodeCall(FireBridgeV2.checkCutover, ()));
        assertEq(bridge.getValidDstChains().length, 1);
        bridge.removeDstChains(routes);
        upgrade();
        assertEq(bridge.getValidDstChains().length, 0);
        vm.expectRevert(FireBridgeV2.NativeBridgeDisabled.selector);
        bridge.addDstChains(routes);
        vm.expectRevert(FireBridgeV2.NativeBridgeDisabled.selector);
        bridge.addEVMCrosschainRequest(56, USER, AMOUNT);
        vm.expectRevert(FireBridgeV2.NativeBridgeDisabled.selector);
        bridge.addCrosschainRequest(routes[0], abi.encode(USER), AMOUNT);
        Request memory r;
        vm.expectRevert(FireBridgeV2.NativeBridgeDisabled.selector);
        bridge.confirmCrosschainRequest(r);
    }
}
