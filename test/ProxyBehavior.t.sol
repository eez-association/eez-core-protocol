// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {deployCrossChainProxyImplementation} from "../deployment/CrossChainProxyDeployment.sol";
import {EEZ} from "../src/EEZ.sol";
import {EEZL2} from "../src/L2/EEZL2.sol";
import {EEZBase} from "../src/base/EEZBase.sol";
import {EEZCrossChainBeaconProxyBytecode} from "../src/base/EEZCrossChainBeaconProxyBytecode.sol";
import {IEEZ} from "../src/interfaces/IEEZ.sol";
import {ICrossChainProxy} from "../src/interfaces/ICrossChainProxy.sol";

/// @dev Compiled EEZCrossChainBeaconProxy init code. Loaded from the artifact because the proxy targets a
///      different EVM version than EEZ, so one file cannot import both.
function proxyInitCode() view returns (bytes memory) {
    return Vm(address(uint160(uint256(keccak256("hevm cheat code")))))
        .getCode("EEZCrossChainBeaconProxy.sol:EEZCrossChainBeaconProxy");
}

/// @dev Stands in for a later proxy implementation.
contract UpgradedProxyImplementation {
    fallback() external payable {
        bytes memory result = bytes("upgraded");
        assembly { return(add(result, 0x20), mload(result)) }
    }
}

contract GasBurningRecovery {
    receive() external payable {
        assembly { invalid() }
    }
}

contract RecordingRecovery {
    uint256 public calls;

    receive() external payable {
        ++calls;
    }
}

contract ProxyManagerHarness {
    address public RECOVERY_ADDRESS;
    address public getCrossChainProxyImplementation;
    address public observedSource;
    uint256 public observedValue;
    bytes public observedData;

    constructor(address recovery) {
        RECOVERY_ADDRESS = recovery;
        getCrossChainProxyImplementation = deployCrossChainProxyImplementation();
    }

    function implementation() external view returns (address) {
        return getCrossChainProxyImplementation;
    }

    function setProxyImplementation(address next) external {
        getCrossChainProxyImplementation = next;
    }

    function deploy(bytes32 salt) external returns (address proxy) {
        bytes memory initCode = proxyInitCode();
        assembly {
            proxy := create2(0, add(initCode, 0x20), mload(initCode), salt)
        }
        require(proxy != address(0), "proxy deployment failed");
    }

    function executeCrossChainCall(address source, bytes calldata data) external payable returns (bytes memory) {
        observedSource = source;
        observedValue = msg.value;
        observedData = data;
        return bytes("forwarded");
    }

    function callSelf(address proxy) external {
        ICrossChainProxy(proxy).executeOnBehalf(proxy, 0, abi.encodeWithSignature("staticCheck()"));
    }

    function staticCrossChainCall(address, bytes calldata data) external pure returns (bytes memory) {
        return data;
    }
}

/// @dev Runs EEZ in delegatecall context to test CREATE2 address prediction.
contract DelegateEEZHarness {
    address internal immutable implementation;

    constructor(address impl) {
        implementation = impl;
    }

    fallback() external payable {
        address impl = implementation;
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}

contract ProxyBehaviorTest is Test {
    bytes4 private constant STATIC_CHECK_SELECTOR = bytes4(keccak256("staticCheck()"));

    function testFuzz_MalformedAdminSelectorForwardsForOtherCallers(bytes calldata suffix) public {
        ProxyManagerHarness manager = new ProxyManagerHarness(address(0xCAFE));
        address proxy = manager.deploy(0);
        // A selector alone, or arbitrary payload, must be forwarded without local decoding.
        bytes memory data = abi.encodePacked(ICrossChainProxy.executeOnBehalf.selector, suffix);
        vm.deal(address(this), 1 ether);
        (bool ok, bytes memory result) = proxy.call{value: 1 ether}(data);
        assertTrue(ok);
        assertEq(result, bytes("forwarded"));
        assertEq(manager.observedData(), data);
        assertEq(manager.observedValue(), 1 ether);
    }

    function test_MalformedAdminCallStillRevertsForManager() public {
        ProxyManagerHarness manager = new ProxyManagerHarness(address(0xCAFE));
        address proxy = manager.deploy(0);
        vm.prank(address(manager));
        (bool ok,) = proxy.call(abi.encodePacked(ICrossChainProxy.executeOnBehalf.selector));
        assertFalse(ok);
        assertEq(manager.observedSource(), address(0));
    }

    function testFuzz_StaticCheckForwardsValueAndTrailingData(bytes calldata suffix) public {
        ProxyManagerHarness manager = new ProxyManagerHarness(address(0xCAFE));
        address proxy = manager.deploy(0);
        vm.deal(address(this), 1 ether);
        bytes memory data = abi.encodePacked(STATIC_CHECK_SELECTOR, suffix);
        (bool ok, bytes memory result) = proxy.call{value: 1 ether}(data);
        assertTrue(ok);
        assertEq(result, bytes("forwarded"));
        assertEq(manager.observedSource(), address(this));
        assertEq(manager.observedValue(), 1 ether);
        assertEq(manager.observedData(), data);
        assertEq(proxy.balance, 0);
    }

    function test_StaticDetectorRunsOnlyOnDirectImplementationCalls() public {
        ProxyManagerHarness manager = new ProxyManagerHarness(address(0xCAFE));
        address proxy = manager.deploy(0);
        // Through a proxy the selector is ordinary calldata, even when the proxy calls itself.
        manager.callSelf(proxy);
        assertEq(manager.observedSource(), proxy);
        address implementation = manager.getCrossChainProxyImplementation();
        (bool ok, bytes memory result) = implementation.call{gas: 1000}(abi.encodeWithSelector(STATIC_CHECK_SELECTOR));
        assertTrue(ok, "mutable detector fits the probe gas budget");
        assertEq(result.length, 0);
        (ok,) = implementation.staticcall{gas: 1000}(abi.encodeWithSelector(STATIC_CHECK_SELECTOR));
        assertFalse(ok);
        // Any other direct call has no beacon to forward to.
        (ok,) = implementation.call(hex"12345678");
        assertFalse(ok);
    }

    function testFuzz_StaticCheckFromOtherCallerInStaticContext(bytes calldata suffix) public {
        ProxyManagerHarness manager = new ProxyManagerHarness(address(0xCAFE));
        address proxy = manager.deploy(0);
        bytes memory data = abi.encodePacked(STATIC_CHECK_SELECTOR, suffix);
        (bool ok, bytes memory result) = proxy.staticcall(data);
        assertTrue(ok);
        assertEq(result, data);
        assertEq(manager.observedSource(), address(0));
    }

    function test_ExistingProxyFollowsUpdatedImplementation() public {
        ProxyManagerHarness manager = new ProxyManagerHarness(address(0xCAFE));
        address proxy = manager.deploy(0);
        bytes memory data = hex"12345678";
        (bool ok, bytes memory result) = proxy.call(data);
        assertTrue(ok);
        assertEq(result, bytes("forwarded"));
        (ok, result) = proxy.staticcall(data);
        assertTrue(ok);
        assertEq(result, data);

        // The proxy reads the implementation from its beacon on every call.
        manager.setProxyImplementation(address(new UpgradedProxyImplementation()));
        (ok, result) = proxy.call(data);
        assertTrue(ok);
        assertEq(result, bytes("upgraded"));
    }

    function test_DelegatecallEEZProxyPredictionRecoveryAndAuthorization() public {
        address recovery = makeAddr("recovery");
        EEZ implementation = new EEZ(recovery, deployCrossChainProxyImplementation());
        EEZ delegated = EEZ(address(new DelegateEEZHarness(address(implementation))));
        address predicted = delegated.computeCrossChainProxyAddress(address(0xBEEF), 1);
        uint256 recoveryBefore = recovery.balance;
        vm.deal(predicted, 1 ether);

        address actual = delegated.createCrossChainProxy(address(0xBEEF), 1);
        assertGt(actual.code.length, 0);
        assertEq(actual, predicted);
        assertEq(delegated.getOrCreateCrossChainProxy(address(0xBEEF), 1), actual);
        assertEq(actual.balance, 0);
        assertEq(recovery.balance, recoveryBefore + 1 ether);

        // The deploying EEZ proxy is authorized; its implementation is not.
        bytes memory payload = abi.encodeCall(
            ICrossChainProxy.executeOnBehalf,
            (address(implementation), uint64(0), abi.encodeCall(IEEZ.RECOVERY_ADDRESS, ()))
        );
        vm.prank(address(delegated));
        (bool ok, bytes memory result) = actual.call(payload);
        assertTrue(ok);
        assertEq(abi.decode(result, (address)), recovery);
        vm.prank(address(implementation));
        (ok, result) = actual.call(payload);
        assertFalse(ok);
        assertEq(result, abi.encodeWithSelector(EEZ.ExecutionNotInCurrentBlock.selector, uint64(1)));
    }

    function testFuzz_PinnedBytecodeDeployment(bool onL2, bool delegated, address remote) public {
        address recovery = makeAddr("pinned-recovery");
        address proxyImplementation = deployCrossChainProxyImplementation();
        EEZBase implementation = onL2
            ? EEZBase(address(new EEZL2(2, address(this), false, recovery, proxyImplementation)))
            : EEZBase(address(new EEZ(recovery, proxyImplementation)));
        EEZBase manager = delegated ? EEZBase(address(new DelegateEEZHarness(address(implementation)))) : implementation;
        EEZCrossChainBeaconProxyBytecode provider = manager.PROXY_INIT_CODE_PROVIDER_CONTRACT();
        assertGt(address(provider).code.length, 0);
        assertEq(address(provider), address(implementation.PROXY_INIT_CODE_PROVIDER_CONTRACT()));
        bytes32 initHash = keccak256(provider.getProxyBytecode());
        assertEq(manager.PROXY_INIT_CODE_HASH(), initHash);
        uint64 remoteRollupId = onL2 ? 0 : 1;
        bytes32 salt = keccak256(abi.encodePacked(remoteRollupId, remote));
        address predicted =
            address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(manager), salt, initHash)))));
        assertEq(manager.computeCrossChainProxyAddress(remote, remoteRollupId), predicted);
        vm.deal(predicted, 1 ether);
        vm.expectCall(address(provider), abi.encodeCall(EEZCrossChainBeaconProxyBytecode.getProxyBytecode, ()));
        address actual = manager.createCrossChainProxy(remote, remoteRollupId);
        assertEq(actual, predicted);
        assertGt(actual.code.length, 0);
        assertEq(actual.balance, 0);
        assertEq(recovery.balance, 1 ether);
        (bool authorized, address original, uint64 rollupId) = manager.authorizedProxies(actual);
        assertTrue(authorized);
        assertEq(original, remote);
        assertEq(rollupId, remoteRollupId);

        // The provider supplies bytes; only the manager may direct the resulting proxy.
        bytes memory payload = abi.encodeCall(
            ICrossChainProxy.executeOnBehalf, (address(manager), uint64(0), abi.encodeCall(IEEZ.RECOVERY_ADDRESS, ()))
        );
        vm.prank(address(manager));
        (bool ok, bytes memory result) = actual.call(payload);
        assertTrue(ok);
        assertEq(abi.decode(result, (address)), recovery);
        vm.prank(address(provider));
        (ok,) = actual.call(payload);
        assertFalse(ok);

        // Already authorized proxies do not need another provider read.
        vm.mockCallRevert(
            address(provider), abi.encodeCall(EEZCrossChainBeaconProxyBytecode.getProxyBytecode, ()), hex"1234"
        );
        assertEq(manager.getOrCreateCrossChainProxy(remote, remoteRollupId), actual);
        vm.clearMockedCalls();
        vm.expectRevert();
        manager.createCrossChainProxy(remote, remoteRollupId);
    }

    function test_ProviderReadFailureDoesNotAuthorizeProxy() public {
        EEZ manager = new EEZ(address(0xCAFE), deployCrossChainProxyImplementation());
        address predicted = manager.computeCrossChainProxyAddress(address(0xBEEF), 1);
        vm.mockCallRevert(
            address(manager.PROXY_INIT_CODE_PROVIDER_CONTRACT()),
            abi.encodeCall(EEZCrossChainBeaconProxyBytecode.getProxyBytecode, ()),
            hex"1234"
        );
        vm.expectRevert(bytes(hex"1234"));
        manager.createCrossChainProxy(address(0xBEEF), 1);
        (bool authorized,,) = manager.authorizedProxies(predicted);
        assertFalse(authorized);
        assertEq(predicted.code.length, 0);
        vm.clearMockedCalls();
        assertEq(manager.createCrossChainProxy(address(0xBEEF), 1), predicted);
    }

    function test_RecoveryCallsContractOnlyForPrefundedProxy() public {
        RecordingRecovery recovery = new RecordingRecovery();
        EEZ manager = new EEZ(address(recovery), deployCrossChainProxyImplementation());
        manager.createCrossChainProxy(address(1), 1);
        assertEq(recovery.calls(), 0);
        address predicted = manager.computeCrossChainProxyAddress(address(2), 1);
        vm.deal(predicted, 1 ether);
        assertEq(manager.createCrossChainProxy(address(2), 1), predicted);
        assertEq(recovery.calls(), 1);
        assertEq(address(recovery).balance, 1 ether);
        assertEq(predicted.balance, 0);
    }

    function test_DeploymentCanSucceedAfterRecoveryExhaustsForwardedGas() public {
        GasBurningRecovery recovery = new GasBurningRecovery();
        ProxyManagerHarness manager = new ProxyManagerHarness(address(recovery));
        bytes32 initHash = keccak256(proxyInitCode());
        address predicted = address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(manager), bytes32(0), initHash))))
        );
        vm.deal(predicted, 1 ether);
        // Sweep capped at 100k: a burner costs at most that, so a modest gas budget still deploys.
        address proxy = manager.deploy{gas: 500_000}(0);
        assertEq(proxy, predicted);
        assertGt(proxy.code.length, 0);
        assertEq(proxy.balance, 1 ether);
        assertEq(address(recovery).balance, 0);

        vm.deal(address(this), 2 ether);
        (bool ok, bytes memory answer) = proxy.call{value: 2 ether}(hex"1234");
        assertTrue(ok);
        assertEq(answer, bytes("forwarded"));
        assertEq(manager.observedValue(), 2 ether);
        assertEq(proxy.balance, 1 ether);
    }
}
