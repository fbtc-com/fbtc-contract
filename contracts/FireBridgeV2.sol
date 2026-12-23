// SPDX-License-Identifier: LGPL-3.0-only
pragma solidity 0.8.20;

import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {Request, ChainCode} from "./Common.sol";
import {FireBridge} from "./FireBridge.sol";
import {FToken} from "./base/FToken.sol";

interface IMigrationHub {
    function token() external view returns (address);
    function fireBridge() external view returns (address);
    function totalLiability() external view returns (uint256);
    function registerMintedMigration(uint32 eid, bytes32 id, bytes32 snapshot, uint256 amount, uint256 beforeBalance)
        external;
}

/// @notice Ethereum-only UUPS implementation. V1 storage, BTC issuance and settlement are unchanged.
contract FireBridgeV2 is FireBridge {
    using EnumerableSet for EnumerableSet.Bytes32Set;

    struct Opening {
        uint32 eid;
        bytes32 snapshotBlockHash;
        uint256 amount;
    }

    IMigrationHub public immutable migrationHub;
    uint256 public immutable migrationCap;
    // First new proxy storage field after the complete V1 layout.
    bool public migrationCompleted;

    error NativeBridgeDisabled();
    error InvalidMigration();
    event MigrationCompleted(bytes32 indexed migrationId, address indexed hub, uint256 total);

    constructor(address owner_, IMigrationHub hub_, uint256 cap_) FireBridge(owner_, ChainCode.BTC) {
        if (block.chainid != 1 || address(hub_).code.length == 0 || cap_ == 0 || cap_ > 4 * uint256(type(uint64).max)) {
            revert InvalidMigration();
        }
        migrationHub = hub_;
        migrationCap = cap_;
    }

    /// @dev Also used as the postcondition of upgradeToAndCall. Old routes must already have drained off chain.
    function checkCutover() public view {
        if (
            block.chainid != 1 || paused() || migrationCompleted || dstChains.length() != 0
                || migrationHub.fireBridge() != address(this) || migrationHub.token() != fbtc
                || FToken(fbtc).bridge() != address(this) || migrationHub.totalLiability() != 0
        ) revert InvalidMigration();
    }

    /// @notice Governance attests the four finalized satellite supplies. Never accepts a discretionary recipient.
    function migrateToOFT(bytes32 migrationId, Opening[4] calldata openings) external onlyOwner whenNotPaused {
        checkCutover();
        if (migrationId == bytes32(0)) revert InvalidMigration();
        uint32[4] memory eids = [uint32(30181), 30102, 30110, 30184];
        migrationCompleted = true;
        uint256 start = FToken(fbtc).balanceOf(address(migrationHub));
        uint256 total;
        for (uint256 i; i < 4; ++i) {
            Opening calldata entry = openings[i];
            if (entry.eid != eids[i] || entry.snapshotBlockHash == bytes32(0) || entry.amount > type(uint64).max) {
                revert InvalidMigration();
            }
            total += entry.amount;
            if (total > migrationCap) revert InvalidMigration();
            _open(migrationId, entry);
        }
        if (FToken(fbtc).balanceOf(address(migrationHub)) != start + total || migrationHub.totalLiability() != total) {
            revert InvalidMigration();
        }
        emit MigrationCompleted(migrationId, address(migrationHub), total);
    }

    function _open(bytes32 id, Opening calldata entry) private {
        address hub = address(migrationHub);
        FToken token = FToken(fbtc);
        uint256 balance = token.balanceOf(hub);
        if (entry.amount != 0) token.mint(hub, entry.amount);
        migrationHub.registerMintedMigration(entry.eid, id, entry.snapshotBlockHash, entry.amount, balance);
    }

    function addDstChains(bytes32[] memory) external pure override {
        revert NativeBridgeDisabled();
    }

    function addCrosschainRequest(bytes32, bytes memory, uint256)
        public
        pure
        override
        returns (bytes32, Request memory)
    {
        revert NativeBridgeDisabled();
    }

    function addEVMCrosschainRequest(uint256, address, uint256)
        external
        pure
        override
        returns (bytes32, Request memory)
    {
        revert NativeBridgeDisabled();
    }

    function confirmCrosschainRequest(Request memory) external pure override {
        revert NativeBridgeDisabled();
    }

    function getValidDstChains() external pure override returns (bytes32[] memory) {
        return new bytes32[](0);
    }
}
