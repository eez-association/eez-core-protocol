// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IEEZL2} from "../IEEZ.sol";
import {AuthenticatedReceiver} from "../examples/AuthenticatedReceiver.sol";

/// @notice Runs against a fork of the real L2, so it uses the real EEZL2 and real proxy addresses.
///         Cross-chain calls themselves need the composer and are tested on the live network.
///
///   EEZ_L2=<eezL2Address from eez_composerInfo> forge test --fork-url https://eez.dev/composer/l2
contract AuthenticatedReceiverForkTest is Test {
    IEEZL2 eez;
    uint64 l2RollupId;
    address myContractOnL1 = makeAddr("myContractOnL1");
    AuthenticatedReceiver receiver;

    function setUp() public {
        eez = IEEZL2(vm.envAddress("EEZ_L2"));
        l2RollupId = eez.ROLLUP_ID();
        receiver = new AuthenticatedReceiver(eez, myContractOnL1, 0); // counterpart lives on L1 (rollup 0)
    }

    function test_acceptsCounterpartProxy() public {
        // When myContractOnL1 calls across, EEZL2 runs the call through this proxy.
        address proxy = eez.computeCrossChainProxyAddress(myContractOnL1, 0);
        vm.prank(proxy);
        receiver.credit(makeAddr("bob"), 5);
        assertEq(receiver.credits(makeAddr("bob")), 5);
    }

    function test_proxyAddressMatchesWhatEEZCreates() public {
        address predicted = eez.computeCrossChainProxyAddress(myContractOnL1, 0);
        assertEq(eez.getOrCreateCrossChainProxy(myContractOnL1, 0), predicted);
        (bool isProxy, address original, uint64 rid) = eez.authorizedProxies(predicted);
        assertTrue(isProxy);
        assertEq(original, myContractOnL1);
        assertEq(rid, 0);
    }

    function test_rejectsSameAddressOnAnotherRollup() public {
        vm.prank(eez.computeCrossChainProxyAddress(myContractOnL1, l2RollupId + 1));
        vm.expectRevert(AuthenticatedReceiver.Unauthorized.selector);
        receiver.credit(makeAddr("bob"), 5);
    }

    function test_rejectsStranger() public {
        vm.prank(makeAddr("mallory"));
        vm.expectRevert(AuthenticatedReceiver.Unauthorized.selector);
        receiver.credit(makeAddr("bob"), 5);
    }
}
