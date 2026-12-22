// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Script, console} from "forge-std/Script.sol";
import {deployCrossChainProxyImplementation} from "./CrossChainProxyDeployment.sol";
import {EEZProxy} from "../src/proxy/EEZProxy.sol";
import {EEZL2} from "../src/L2/EEZL2.sol";

/// @notice Run on the L2 RPC after registering the rollup on L1.
/// @dev Import no L1 contracts here: they target Amsterdam and would compile EEZL2 for it too.
contract DeployL2 is Script {
    bytes32 internal constant ADMIN_SLOT = bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1);

    function run(
        uint64 rollupId,
        address systemAddress,
        bool useGasLeft,
        address recoveryAddress,
        address upgradeOwner
    )
        external
        returns (EEZL2 EEZContractL2)
    {
        vm.startBroadcast();
        EEZContractL2 = _deployL2(rollupId, systemAddress, useGasLeft, recoveryAddress, upgradeOwner);
        vm.stopBroadcast();
    }

    function _deployL2(
        uint64 rollupId,
        address systemAddress,
        bool useGasLeft,
        address recoveryAddress,
        address upgradeOwner
    )
        internal
        returns (EEZL2 EEZContractL2)
    {
        require(rollupId != 0 && systemAddress != address(0), "Invalid L2 configuration");
        require(recoveryAddress != address(0) && upgradeOwner != address(0), "Zero address");
        address proxyImplementation = deployCrossChainProxyImplementation();
        EEZL2 implementation = new EEZL2(rollupId, systemAddress, useGasLeft, recoveryAddress, proxyImplementation);
        EEZContractL2 = EEZL2(address(new EEZProxy(address(implementation), upgradeOwner)));
        console.log("L2_CROSS_CHAIN_PROXY_IMPLEMENTATION", proxyImplementation);
        console.log("EEZ_L2_IMPLEMENTATION", address(implementation));
        console.log("EEZ_L2_PROXY", address(EEZContractL2));
        console.log("EEZ_L2_PROXY_ADMIN", address(uint160(uint256(vm.load(address(EEZContractL2), ADMIN_SLOT)))));
        console.log("L2_RECOVERY_ADDRESS", EEZContractL2.RECOVERY_ADDRESS());
    }
}
