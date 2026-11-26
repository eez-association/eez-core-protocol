// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {deployRollup} from "../../deployment/RollupDeployment.sol";
import {Rollup} from "../../src/rollupContract/Rollup.sol";

// Test-only proxy for exercising invalid initialization calls after deployment.
contract UninitializedRollupTestProxy is TransparentUpgradeableProxy {
    constructor(address implementation) TransparentUpgradeableProxy(implementation, msg.sender, "") {}

    function _unsafeAllowUninitialized() internal pure override returns (bool) {
        return true;
    }
}

/// @notice Unit tests for the reference per-rollup manager. Uses this test contract as both the
///         registry (`EEZContract`) and the owner so registry-only and owner-only paths are reachable
///         without pranking gymnastics.
contract RollupTest is Test {
    Rollup internal rollup;

    bytes32 internal lastRoot;

    // Ascending proof-system addresses (strictly-increasing requirement).
    address internal ps1 = address(0x1001);
    address internal ps2 = address(0x1002);
    address internal ps3 = address(0x1003);

    bytes32 internal constant VK1 = bytes32(uint256(0x11));
    bytes32 internal constant VK2 = bytes32(uint256(0x22));

    address internal alice = makeAddr("alice");

    /// @dev Stand-in for `EEZ.setRoot` so the escape-hatch path resolves.
    function setRoot(uint64, bytes32 newRoot) external {
        lastRoot = newRoot;
    }

    function setUp() public {
        address[] memory psList = new address[](1);
        psList[0] = ps1;
        bytes32[] memory vks = new bytes32[](1);
        vks[0] = VK1;
        // EEZContract = owner = this contract.
        rollup = deployRollup(address(this), address(this), 1, psList, vks);
    }

    // ── initializer events ──────────────────────────────────────

    function testFuzz_initializerConfigurationReplay(uint256 initialThreshold) public {
        address[] memory psList = new address[](2);
        psList[0] = ps1;
        psList[1] = ps2;
        bytes32[] memory vks = new bytes32[](2);
        vks[0] = VK1;
        vks[1] = VK2;
        _assertInitializerConfigurationLogs(initialThreshold, psList, vks);
    }

    function testFuzz_initializerEmptyConfigurationReplay(uint256 initialThreshold) public {
        _assertInitializerConfigurationLogs(initialThreshold, new address[](0), new bytes32[](0));
    }

    function test_initializerEmptyZeroConfigurationReplay() public {
        _assertInitializerConfigurationLogs(0, new address[](0), new bytes32[](0));
    }

    function _assertInitializerConfigurationLogs(
        uint256 initialThreshold,
        address[] memory psList,
        bytes32[] memory vks
    )
        internal
    {
        vm.recordLogs();
        Rollup deployed = deployRollup(address(this), address(this), initialThreshold, psList, vks);
        Vm.Log[] memory allLogs = vm.getRecordedLogs();
        Vm.Log[] memory logs = new Vm.Log[](2 + psList.length);
        uint256 count;
        for (uint256 i; i < allLogs.length; ++i) {
            Vm.Log memory entry = allLogs[i];
            if (
                entry.emitter == address(deployed)
                    && (entry.topics[0] == keccak256("OwnershipTransferred(address,address)")
                        || entry.topics[0] == keccak256("ThresholdChanged(uint256)")
                        || entry.topics[0] == keccak256("ProofSystemAdded(address,bytes32)"))
            ) logs[count++] = entry;
        }
        assertEq(count, 2 + psList.length);

        // Ownable initialization, then threshold, then membership in initializer input order.
        assertEq(logs.length, 2 + psList.length);
        assertEq(logs[0].topics[0], keccak256("OwnershipTransferred(address,address)"));
        assertEq(logs[1].emitter, address(deployed));
        assertEq(logs[1].topics.length, 1);
        assertEq(logs[1].topics[0], keccak256("ThresholdChanged(uint256)"));
        uint256 replayedThreshold = abi.decode(logs[1].data, (uint256));
        assertEq(replayedThreshold, initialThreshold);
        assertEq(replayedThreshold, deployed.threshold());

        for (uint256 i = 0; i < psList.length; i++) {
            Vm.Log memory entry = logs[i + 2];
            assertEq(entry.emitter, address(deployed));
            assertEq(entry.topics.length, 2);
            assertEq(entry.topics[0], keccak256("ProofSystemAdded(address,bytes32)"));
            address replayedProofSystem = address(uint160(uint256(entry.topics[1])));
            bytes32 replayedKey = abi.decode(entry.data, (bytes32));
            assertEq(replayedProofSystem, psList[i]);
            assertEq(replayedKey, vks[i]);
            assertEq(replayedKey, deployed.verificationKey(replayedProofSystem));
        }
    }

    // ── initializer reverts ─────────────────────────────────────

    function test_constructorZeroEEZContractReverts() public {
        vm.expectRevert(Rollup.InvalidEEZContract.selector);
        new Rollup(address(0));
    }

    function test_initializerLengthMismatchReverts() public {
        address[] memory psList = new address[](1);
        psList[0] = ps1;
        bytes32[] memory vks = new bytes32[](0);
        Rollup uninitialized = _uninitializedProxy();
        vm.expectRevert(Rollup.InvalidConfig.selector);
        uninitialized.initialize(address(this), 0, psList, vks);
    }

    function test_initializerZeroVkeyReverts() public {
        address[] memory psList = new address[](1);
        psList[0] = ps1;
        bytes32[] memory vks = new bytes32[](1);
        vks[0] = bytes32(0);
        Rollup uninitialized = _uninitializedProxy();
        vm.expectRevert(Rollup.InvalidConfig.selector);
        uninitialized.initialize(address(this), 0, psList, vks);
    }

    function test_initializerDuplicatePsReverts() public {
        address[] memory psList = new address[](2);
        psList[0] = ps1;
        psList[1] = ps1;
        bytes32[] memory vks = new bytes32[](2);
        vks[0] = VK1;
        vks[1] = VK2;
        Rollup uninitialized = _uninitializedProxy();
        vm.expectRevert(abi.encodeWithSelector(Rollup.ProofSystemAlreadyAllowed.selector, ps1));
        uninitialized.initialize(address(this), 0, psList, vks);
    }

    function _uninitializedProxy() internal returns (Rollup) {
        return Rollup(address(new UninitializedRollupTestProxy(address(new Rollup(address(this))))));
    }

    // ── checkProofSystemsAndGetVkeys ────────────────────────────

    function test_checkProofSystemsBelowThresholdReverts() public {
        rollup.setThreshold(2);
        address[] memory q = new address[](1);
        q[0] = ps1;
        vm.expectRevert(abi.encodeWithSelector(Rollup.ThresholdNotMet.selector, 1, 2));
        rollup.checkProofSystemsAndGetVkeys(q);
    }

    function test_checkProofSystemsNonIncreasingReverts() public {
        rollup.addProofSystem(ps2, VK2);
        address[] memory q = new address[](2);
        q[0] = ps2;
        q[1] = ps1; // out of order
        vm.expectRevert(abi.encodeWithSelector(Rollup.ProofSystemNotAllowed.selector, ps1));
        rollup.checkProofSystemsAndGetVkeys(q);
    }

    function test_checkProofSystemsDuplicateCannotMeetThreshold() public {
        rollup.setThreshold(2);
        address[] memory q = new address[](2);
        q[0] = ps1;
        q[1] = ps1;
        vm.expectRevert(abi.encodeWithSelector(Rollup.ProofSystemNotAllowed.selector, ps1));
        rollup.checkProofSystemsAndGetVkeys(q);
    }

    function test_checkProofSystemsRejectsZeroEvenWithConfiguredKey() public {
        rollup.addProofSystem(address(0), VK2);
        address[] memory q = new address[](1);
        vm.expectRevert(abi.encodeWithSelector(Rollup.ProofSystemNotAllowed.selector, address(0)));
        rollup.checkProofSystemsAndGetVkeys(q);
    }

    function test_checkProofSystemsUnknownReverts() public {
        address[] memory q = new address[](1);
        q[0] = ps3; // never added
        vm.expectRevert(abi.encodeWithSelector(Rollup.ProofSystemNotAllowed.selector, ps3));
        rollup.checkProofSystemsAndGetVkeys(q);
    }

    function test_checkProofSystemsSuccessMulti() public {
        rollup.addProofSystem(ps2, VK2);
        address[] memory q = new address[](2);
        q[0] = ps1;
        q[1] = ps2;
        bytes32[] memory vks = rollup.checkProofSystemsAndGetVkeys(q);
        assertEq(vks[0], VK1);
        assertEq(vks[1], VK2);
    }

    // ── rollupContractRegistered ────────────────────────────────

    function test_registerNonRegistryReverts() public {
        vm.prank(address(uint160(address(this)) - 1));
        vm.expectRevert(Rollup.NotEEZRegistry.selector);
        rollup.rollupContractRegistered(1, address(this));
        vm.prank(address(uint160(address(this)) + 1));
        vm.expectRevert(Rollup.NotEEZRegistry.selector);
        rollup.rollupContractRegistered(1, address(this));
    }

    function test_registerUnauthorizedRegistrantReverts() public {
        vm.expectRevert(abi.encodeWithSelector(Rollup.UnauthorizedRegistrantAccount.selector, alice));
        rollup.rollupContractRegistered(1, alice);
        assertEq(rollup.rollupId(), 0);
    }

    function test_registerUsesCurrentOwner() public {
        rollup.transferOwnership(alice);
        vm.expectRevert(abi.encodeWithSelector(Rollup.UnauthorizedRegistrantAccount.selector, address(this)));
        rollup.rollupContractRegistered(1, address(this));
        rollup.rollupContractRegistered(1, alice);
        assertEq(rollup.rollupId(), 1);
    }

    function test_registerTwiceReverts() public {
        rollup.rollupContractRegistered(5, address(this));
        assertEq(rollup.rollupId(), 5);
        vm.expectRevert(Rollup.AlreadyRegistered.selector);
        rollup.rollupContractRegistered(6, address(this));
    }

    // ── owner ops ───────────────────────────────────────────────

    function test_addProofSystemZeroVkeyReverts() public {
        vm.expectRevert(Rollup.InvalidConfig.selector);
        rollup.addProofSystem(ps2, bytes32(0));
    }

    function test_addProofSystemAlreadyAllowedReverts() public {
        vm.expectRevert(abi.encodeWithSelector(Rollup.ProofSystemAlreadyAllowed.selector, ps1));
        rollup.addProofSystem(ps1, VK2);
    }

    function test_addProofSystemSuccess() public {
        rollup.addProofSystem(ps2, VK2);
        assertEq(rollup.verificationKey(ps2), VK2);
    }

    function test_removeProofSystemNotAddedReverts() public {
        vm.expectRevert(abi.encodeWithSelector(Rollup.ProofSystemNotAdded.selector, ps3));
        rollup.removeProofSystem(ps3);
    }

    function test_removeProofSystemSuccess() public {
        vm.expectEmit(true, false, false, true, address(rollup));
        emit Rollup.ProofSystemRemoved(ps1);
        rollup.removeProofSystem(ps1);
        assertEq(rollup.verificationKey(ps1), bytes32(0));
    }

    function test_updateVerificationKeyZeroReverts() public {
        vm.expectRevert(Rollup.InvalidConfig.selector);
        rollup.updateVerificationKey(ps1, bytes32(0));
    }

    function test_updateVerificationKeyNotAddedReverts() public {
        vm.expectRevert(abi.encodeWithSelector(Rollup.ProofSystemNotAdded.selector, ps3));
        rollup.updateVerificationKey(ps3, VK2);
    }

    function test_updateVerificationKeySuccess() public {
        vm.expectEmit(true, false, false, true, address(rollup));
        emit Rollup.VerificationKeyUpdated(ps1, VK2);
        rollup.updateVerificationKey(ps1, VK2);
        assertEq(rollup.verificationKey(ps1), VK2);
    }

    function test_setThreshold() public {
        rollup.setThreshold(3);
        assertEq(rollup.threshold(), 3);
    }

    function test_setRootEscapeHatch() public {
        rollup.rollupContractRegistered(1, address(this));
        vm.expectEmit(false, false, false, true, address(rollup));
        emit Rollup.RootEscape(bytes32(uint256(0xDEAD)));
        rollup.setRoot(bytes32(uint256(0xDEAD)));
        assertEq(lastRoot, bytes32(uint256(0xDEAD)));
    }

    function test_ownerOpsOnlyOwner() public {
        bytes memory expected = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);
        vm.startPrank(alice);
        vm.expectRevert(expected);
        rollup.setThreshold(9);
        vm.expectRevert(expected);
        rollup.addProofSystem(ps2, VK2);
        vm.expectRevert(expected);
        rollup.removeProofSystem(ps1);
        vm.expectRevert(expected);
        rollup.updateVerificationKey(ps1, VK2);
        vm.stopPrank();
    }
}
