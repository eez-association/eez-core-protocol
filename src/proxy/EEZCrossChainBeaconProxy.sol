// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {IEEZ} from "../interfaces/IEEZ.sol";

/// @title EEZCrossChainBeaconProxy
/// @notice Beacon proxy deployed via CREATE2 for each remote address; delegates to `CrossChainProxy`.
/// @dev The deploying EEZ contract (`EEZ` on L1, `EEZL2` on L2) is the beacon: every call reads the
///      implementation from it, so upgrading EEZ upgrades all proxies.
///      BeaconProxy also stores the beacon in its ERC-1967 slot, where `CrossChainProxy` reads the EEZ address.
///      It declares no functions of its own, so every selector reaches the implementation.
contract EEZCrossChainBeaconProxy is BeaconProxy {
    /// @dev Gas cap for the constructor's ether recovery. Bounds what a gas-burning recovery address
    ///      can cost, so deployment still completes after a failed sweep; ample for any plain receiver.
    uint256 private constant RECOVERY_ETHER_GAS = 100_000;

    /// @notice Sets the deploying EEZ contract as the beacon and sweeps predeployed ether.
    /// @dev No constructor arguments: the init code hash is the same for every proxy.
    constructor() BeaconProxy(msg.sender, "") {
        // Best-effort sweep of ether sent here before deployment (otherwise stuck —
        // the proxy only forwards msg.value). Ignore transfer failure; ETH then stays here.
        uint256 predeployedEther = address(this).balance;
        if (predeployedEther != 0) {
            // EVM forwards min(RECOVERY_ETHER_GAS, gas available).
            IEEZ(msg.sender).RECOVERY_ADDRESS().call{value: predeployedEther, gas: RECOVERY_ETHER_GAS}("");
        }
    }

    /// @dev Reads the current implementation from EEZ on each call.
    function _implementation() internal view override returns (address) {
        return IEEZ(_getBeacon()).getCrossChainProxyImplementation();
    }
}
