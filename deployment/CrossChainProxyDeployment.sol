// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Vm} from "forge-std/Vm.sol";

/// @notice Deploys the `CrossChainProxy` implementation passed to the EEZ and EEZL2 constructors.
/// @dev Shared by deployment scripts and fixtures. Loaded from the artifact because it is compiled with
///      its own settings (Osaka, no metadata hash), which differ from those of EEZ.
function deployCrossChainProxyImplementation() returns (address implementation) {
    Vm vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    bytes memory initCode = vm.getCode("CrossChainProxy.sol:CrossChainProxy");
    assembly {
        implementation := create(0, add(initCode, 0x20), mload(initCode))
    }
    require(implementation != address(0), "CrossChainProxy deployment failed");
}
