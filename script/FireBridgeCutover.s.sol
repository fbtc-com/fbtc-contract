// SPDX-License-Identifier: LGPL-3.0-only
pragma solidity 0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {Operation, Request, Status, RequestLib, ChainCode} from "../contracts/Common.sol";
import {FireBridge} from "../contracts/FireBridge.sol";
import {FireBridgeV2, IMigrationHub} from "../contracts/FireBridgeV2.sol";
import {FBTCMinter} from "../contracts/FBTCMinter.sol";
import {FToken} from "../contracts/base/FToken.sol";

interface ISpoke {
    function token() external view returns (address);
    function owner() external view returns (address);
    function paths(uint32) external view returns (uint8, bool, uint64, uint64);
}

contract DeployFireBridgeCutover is Script {
    function run() external {
        require(block.chainid == 1 && vm.envUint("EXPECTED_CHAIN_ID") == 1, "Ethereum only");
        FireBridge bridge = FireBridge(vm.envAddress("FIREBRIDGE"));
        IMigrationHub hub = IMigrationHub(vm.envAddress("OFT_HUB"));
        require(bridge.MAIN_CHAIN() == ChainCode.BTC && bridge.fbtc() == vm.envAddress("FBTC"), "wrong bridge");
        require(hub.fireBridge() == address(bridge) && hub.token() == bridge.fbtc(), "wrong hub");
        uint256 cap = vm.envUint("MIGRATION_CAP");
        vm.startBroadcast();
        FireBridgeV2 implementation = new FireBridgeV2(bridge.owner(), hub, cap);
        vm.stopBroadcast();
        console2.log("Implementation", address(implementation));
    }
}

/// @notice Only generates payloads. PLAN_ONLY permits preparing fixed Guard operations before the cutover.
/// Rebuild without PLAN_ONLY immediately before execution and compare the complete payload.
contract FireBridgeCutover is Script {
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    struct Call {
        address authority;
        address target;
        bytes data;
    }

    function run() external view returns (Call memory c) {
        require(block.chainid == vm.envUint("EXPECTED_CHAIN_ID"), "wrong chain");
        FireBridge b = FireBridge(vm.envAddress("FIREBRIDGE"));
        FToken token = FToken(vm.envAddress("FBTC"));
        require(b.fbtc() == address(token) && b.MAIN_CHAIN() == ChainCode.BTC, "wrong bridge");
        bool plan = vm.envOr("PLAN_ONLY", false);
        bytes32 action = keccak256(bytes(vm.envString("CUTOVER_ACTION")));
        c.authority = b.owner();
        c.target = address(b);
        if (action == keccak256("remove-destinations")) {
            bytes32[] memory dst = b.getValidDstChains();
            require(block.chainid == 1 && !b.paused() && dst.length != 0, "check Ethereum routes");
            c.data = abi.encodeCall(FireBridge.removeDstChains, (dst));
        } else if (action == keccak256("pause")) {
            require(_satellite() && !b.paused() && token.bridge() == address(b), "not active satellite");
            c.data = abi.encodeWithSignature("pause()");
        } else if (action == keccak256("upgrade")) {
            FireBridgeV2 next = FireBridgeV2(vm.envAddress("NEW_FIREBRIDGE_IMPLEMENTATION"));
            require(block.chainid == 1 && !b.paused() && token.bridge() == address(b), "Ethereum only");
            require(next.owner() == b.owner() && next.MAIN_CHAIN() == b.MAIN_CHAIN(), "wrong implementation");
            require(
                address(next.migrationHub()) == vm.envAddress("OFT_HUB")
                    && next.migrationCap() == vm.envUint("MIGRATION_CAP"),
                "wrong migration"
            );
            require(
                address(uint160(uint256(vm.load(address(b), IMPLEMENTATION_SLOT))))
                    == vm.envAddress("EXPECTED_FIREBRIDGE_IMPLEMENTATION"),
                "unexpected implementation"
            );
            require(plan || b.getValidDstChains().length == 0, "routes remain");
            c.data = abi.encodeWithSignature(
                "upgradeToAndCall(address,bytes)", address(next), abi.encodeCall(FireBridgeV2.checkCutover, ())
            );
        } else if (action == keccak256("switch-token")) {
            require(_satellite() && (plan || b.paused()) && token.bridge() == address(b), "check old bridge");
            ISpoke spoke = ISpoke(vm.envAddress("OFT_SPOKE"));
            (uint8 mode, bool rx,,) = spoke.paths(30101);
            require(
                spoke.token() == address(token) && spoke.owner() == vm.envAddress("OFT_SAFE") && mode == 0 && !rx,
                "check spoke"
            );
            c = Call(token.owner(), address(token), abi.encodeCall(FToken.setBridge, (address(spoke))));
        } else if (action == keccak256("revoke-role")) {
            FBTCMinter m = FBTCMinter(b.minter());
            bytes32 role = vm.envBytes32("LEGACY_ROLE");
            address member = vm.envAddress("LEGACY_ROLE_MEMBER");
            require(m.hasRole(role, member) && address(m.bridge()) == address(b), "check member");
            if (block.chainid == 1) {
                require(role == m.CROSSCHAIN_ROLE(), "preserve BTC roles");
                if (!plan) FireBridgeV2(address(b)).checkCutover();
            } else {
                require(
                    _satellite() && (role == m.MINT_ROLE() || role == m.BURN_ROLE() || role == m.CROSSCHAIN_ROLE()),
                    "wrong role"
                );
                require(
                    plan
                        || (b.paused() && token.bridge() != address(b) && token.bridge() == vm.envAddress("OFT_SPOKE")),
                    "not switched"
                );
            }
            c = Call(m.owner(), address(m), abi.encodeWithSignature("revokeRole(bytes32,address)", role, member));
        } else if (action == keccak256("migrate")) {
            require(block.chainid == 1 && !plan, "final snapshots only");
            FireBridgeV2 v2 = FireBridgeV2(address(b));
            v2.checkCutover();
            FBTCMinter m = FBTCMinter(b.minter());
            require(m.getRoleMemberCount(m.CROSSCHAIN_ROLE()) == 0, "legacy operators");
            require(
                address(v2.migrationHub()) == vm.envAddress("OFT_HUB")
                    && v2.migrationCap() == vm.envUint("MIGRATION_CAP"),
                "wrong hub or cap"
            );
            uint32[4] memory ids = [uint32(30181), 30102, 30110, 30184];
            bytes32[] memory hashes = vm.envBytes32("SNAPSHOT_HASHES", ",");
            uint256[] memory amounts = vm.envUint("OPENING_AMOUNTS", ",");
            bytes32 id = vm.envBytes32("MIGRATION_ID");
            require(hashes.length == 4 && amounts.length == 4 && id != 0, "invalid batch");
            FireBridgeV2.Opening[4] memory batch;
            uint256 total;
            for (uint256 i; i < 4; ++i) {
                require(hashes[i] != 0 && amounts[i] <= type(uint64).max, "invalid opening");
                batch[i] = FireBridgeV2.Opening(ids[i], hashes[i], amounts[i]);
                total += amounts[i];
            }
            require(total <= v2.migrationCap(), "cap exceeded");
            c.data = abi.encodeCall(FireBridgeV2.migrateToOFT, (id, batch));
        } else if (action == keccak256("confirm-crosschain")) {
            require(!plan && !b.paused(), "not settling");
            c = _confirmCrosschain(b);
        } else {
            revert("unknown action");
        }
        console2.log("Authority", c.authority);
        console2.log("Target", c.target);
        console2.logBytes(c.data);
    }

    function _satellite() private view returns (bool) {
        return block.chainid == 5000 || block.chainid == 56 || block.chainid == 42161 || block.chainid == 8453;
    }

    function _confirmCrosschain(FireBridge bridge) private view returns (Call memory) {
        (bytes32 hash, Request memory request) = abi.decode(vm.envBytes("LEGACY_REQUEST"), (bytes32, Request));
        require(request.op == Operation.CrosschainRequest && request.dstChain == bridge.chain(), "wrong request");
        request.op = Operation.CrosschainConfirm;
        request.status = Status.Unused;
        request.extra = abi.encode(hash);
        require(RequestLib.getCrossSourceRequestHash(request) == hash, "wrong source hash");
        FBTCMinter minter = FBTCMinter(bridge.minter());
        address operator = vm.envAddress("LEGACY_OPERATOR");
        require(minter.hasRole(minter.CROSSCHAIN_ROLE(), operator), "wrong operator");
        return Call(operator, address(minter), abi.encodeCall(FBTCMinter.confirmCrosschainRequest, (request)));
    }
}
