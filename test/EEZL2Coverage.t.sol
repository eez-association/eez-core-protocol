// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {deployCrossChainProxyImplementation} from "../deployment/CrossChainProxyDeployment.sol";
import {EEZL2} from "../src/L2/EEZL2.sol";
import {StaticRetryReader} from "./mocks/StaticRetryReader.sol";
import {EEZBase} from "../src/base/EEZBase.sol";
import {
    ExecutionEntry,
    CrossChainCall,
    ExpectedOutgoingCrossChainCall,
    StaticExecutionEntryL2
} from "../src/interfaces/IEEZL2.sol";
import {Counter, CounterAndProxy, PROXY_CALL_GAS} from "./mocks/CounterContracts.sol";
import {BaseL2} from "./BaseL2.t.sol";

/// @notice View target used as a static sub-call destination.
contract ViewTargetL2 {
    uint256 public value;

    function setValue(uint256 v) external {
        value = v;
    }

    function getValue() external view returns (uint256) {
        return value;
    }

    receive() external payable {}
}

/// @notice Performs a cross-chain STATICCALL through a proxy from inside an entry's call,
///         exercising the nested `staticCrossChainCall` path + the proxy's static-context detection.
contract StaticReaderL2 is StaticRetryReader {
    function observe(address proxy, bytes calldata data, bool readOnly) external returns (bool, bytes memory) {
        if (readOnly) return proxy.staticcall(data);
        return proxy.call(data);
    }

    function readUint(address proxy, bytes calldata data) external view returns (uint256) {
        (bool ok, bytes memory ret) = proxy.staticcall(data);
        require(ok, "static read failed");
        return abi.decode(ret, (uint256));
    }
}

/// @notice Fires one reentrant (outgoing) cross-chain call through a proxy, requires success,
///         returns a constant — drives an outgoing reentrant frame from inside an entry.
///         The explicit gas keeps the L2 gas-folded call hash reproducible by a probe.
contract OutgoingForwarderL2 {
    function fire(address proxy, bytes calldata data) external returns (uint256) {
        (bool ok,) = proxy.call{gas: PROXY_CALL_GAS}(data);
        require(ok, "outgoing call failed");
        return 9;
    }
}

/// @notice Coverage tests for `src/L2/EEZL2.sol` — value forwarding, executeIncomingCrossChainCall,
///         reentrant ExpectedOutgoing success path, and nested + top-level staticCrossChainCall.
contract EEZL2CoverageTest is BaseL2 {
    ViewTargetL2 public target;

    function setUp() public override {
        super.setUp();
        target = new ViewTargetL2();
    }

    // ──────────────────────────────────────────────
    //  msg.value forwarding to SYSTEM_ADDRESS
    // ──────────────────────────────────────────────

    function test_ExecuteCrossChainCall_ForwardsValueToSystem() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory callData = abi.encodeCall(ViewTargetL2.setValue, (42));

        // The proxy forwards msg.value to the manager; the manager forwards it to SYSTEM_ADDRESS.
        // The cross-chain call hash is computed with msg.value = 5 (it's part of the hash).
        uint256 sentValue = 5;
        // Balance read first: it warms SYSTEM_ADDRESS in the test frame, so the probe and the real
        // call observe identical warmth on the pre-capture value-forwarding path.
        uint256 sysBefore = SYSTEM_ADDRESS.balance;
        uint64 callGas = _probeOutgoing(address(this), proxy, sentValue, callData);
        // Inbound call: source = (this caller, this L2), target = (target, remote proxy rollup).
        bytes32 crossChainCallHash =
            _outgoingCallHash(address(this), address(target), REMOTE_ROLLUP_ID, sentValue, callGas, callData);

        // Inner forwarded call still carries cc.value (independent of the inbound msg.value).
        CrossChainCall memory cc = _cc(address(target), 0, callData, address(this), REMOTE_ROLLUP_ID);
        // The top-level call executes on this L2: target rollup = ROLLUP_ID, source = the call's own pair.
        bytes32 callHash =
            _ccHash(NOT_STATIC_CALL, address(this), REMOTE_ROLLUP_ID, address(target), TEST_ROLLUP_ID, 0, callData);

        ExecutionEntry memory entry;
        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = cc;
        entry.proxyEntryHash = crossChainCallHash;
        entry.incomingCalls = calls;
        entry.expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](0);
        entry.success = true;
        entry.returnData = "";
        entry.rollingHash = _rhSingle(crossChainCallHash, callHash, true, "");
        _loadSingle(entry);

        vm.expectEmit(true, true, false, true, address(manager));
        emit EEZL2.CrossChainCallExecuted(crossChainCallHash, proxy, address(this), callData, sentValue, callGas);
        (bool success,) = proxy.call{value: sentValue, gas: CALL_GAS}(callData);
        assertTrue(success);
        assertEq(SYSTEM_ADDRESS.balance, sysBefore + sentValue, "value must be forwarded to SYSTEM_ADDRESS");
        assertEq(target.value(), 42);
    }

    function test_ExecuteCrossChainCall_EtherTransferFailed() public {
        // System address is a contract with no payable receive → transfer fails.
        RejectEther rejecter = new RejectEther();
        EEZL2 mgr2 =
            new EEZL2(TEST_ROLLUP_ID, address(rejecter), false, SYSTEM_ADDRESS, deployCrossChainProxyImplementation());
        address proxy = mgr2.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory callData = abi.encodeCall(ViewTargetL2.setValue, (1));

        bytes32 h =
            _ccHash(NOT_STATIC_CALL, address(this), TEST_ROLLUP_ID, address(target), REMOTE_ROLLUP_ID, 3, callData);
        bytes32 callHash =
            _ccHash(NOT_STATIC_CALL, address(this), REMOTE_ROLLUP_ID, address(target), TEST_ROLLUP_ID, 0, callData);
        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = _cc(address(target), 0, callData, address(this), REMOTE_ROLLUP_ID);
        ExecutionEntry memory entry;
        entry.proxyEntryHash = h;
        entry.incomingCalls = calls;
        entry.expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](0);
        entry.success = true;
        entry.rollingHash = _rhSingle(h, callHash, true, "");
        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0] = entry;
        vm.prank(address(rejecter));
        mgr2.loadExecutionTable(entries, new StaticExecutionEntryL2[](0));

        // The EtherTransferFailed error bubbles up through the proxy as a revert.
        (bool ok,) = proxy.call{value: 3}(callData);
        assertFalse(ok, "transfer to non-payable system address must fail");
    }

    // ──────────────────────────────────────────────
    //  executeIncomingCrossChainCall
    // ──────────────────────────────────────────────

    function test_IncomingCrossChainCall_EmptyEntries() public {
        vm.prank(SYSTEM_ADDRESS);
        vm.expectRevert(EEZL2.EmptyEntries.selector);
        manager.executeIncomingCrossChainCall(new ExecutionEntry[](0), new StaticExecutionEntryL2[](0));
    }

    function test_IncomingCrossChainCall_EmptyIncomingCalls() public {
        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0].proxyEntryHash = bytes32(uint256(1));
        vm.prank(SYSTEM_ADDRESS);
        vm.expectRevert(EEZL2.EmptyIncomingCalls.selector);
        manager.executeIncomingCrossChainCall(entries, new StaticExecutionEntryL2[](0));
    }

    function test_IncomingCrossChainCall_NotSystem() public {
        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        vm.expectRevert(EEZL2.Unauthorized.selector);
        manager.executeIncomingCrossChainCall(entries, new StaticExecutionEntryL2[](0));
    }

    function test_IncomingCrossChainCall_EntryHashMismatch() public {
        // incomingCalls[0]'s hash won't equal entries[0].proxyEntryHash.
        bytes memory data = abi.encodeCall(ViewTargetL2.setValue, (7));
        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0].proxyEntryHash = bytes32(uint256(0xBAD));
        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = _cc(address(target), 0, data, address(0xABCD), REMOTE_ROLLUP_ID);
        entries[0].incomingCalls = calls;
        entries[0].expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](0);

        vm.prank(SYSTEM_ADDRESS);
        vm.expectRevert(EEZL2.EntryHashMismatch.selector);
        manager.executeIncomingCrossChainCall(entries, new StaticExecutionEntryL2[](0));
    }

    function test_IncomingCrossChainCall_Success() public {
        address sourceAddr = address(0xABCD);
        uint64 sourceRollup = REMOTE_ROLLUP_ID;
        bytes memory data = abi.encodeCall(ViewTargetL2.setValue, (123));
        uint256 value = 0; // setValue is non-payable; keep the forwarded value at 0

        // entries[0].incomingCalls[0] is the inbound call delivered via the source proxy.
        // The inbound call's hash binds source = (sourceAddr, sourceRollup), target = (destination, ROLLUP_ID).
        bytes32 inboundHash =
            _ccHash(NOT_STATIC_CALL, sourceAddr, sourceRollup, address(target), TEST_ROLLUP_ID, value, data);

        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = _cc(address(target), value, data, sourceAddr, sourceRollup);

        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0].proxyEntryHash = inboundHash;
        entries[0].incomingCalls = calls;
        entries[0].expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](0);
        entries[0].success = true;
        entries[0].returnData = abi.encode(uint256(777));
        // The inbound call executes on this L2 with the same identity as the entry's proxyEntryHash.
        entries[0].rollingHash = _rhSingle(inboundHash, inboundHash, true, "");

        // The system-driven path emits the same consumption signal as proxy-driven consumption.
        vm.expectEmit(true, true, true, true);
        emit EEZL2.ExecutionConsumed(inboundHash, 0);

        vm.prank(SYSTEM_ADDRESS);
        bytes memory ret = manager.executeIncomingCrossChainCall{value: value}(entries, new StaticExecutionEntryL2[](0));

        assertEq(ret, abi.encode(uint256(777)));
        assertEq(target.value(), 123);
        assertEq(manager.entryIndex(), 1, "entryIndex advances past entries[0]");
    }

    // ──────────────────────────────────────────────
    //  Reentrant ExpectedOutgoing success path
    // ──────────────────────────────────────────────

    /// An entry whose call reenters the manager via a proxy, matched against
    /// `expectedOutgoingCalls[0]` (NESTED_BEGIN/END folded into the rolling hash).
    function test_ExpectedOutgoingCall_SuccessPath() public {
        // Inner target: a proxy on this L2 for a Counter living on MAINNET (rollup 0).
        address counterL1 = address(0xC0117E1);
        address counterProxy = manager.createCrossChainProxy(counterL1, MAINNET);
        CounterAndProxy cap = new CounterAndProxy(Counter(counterProxy));

        address outerProxy = manager.createCrossChainProxy(address(cap), REMOTE_ROLLUP_ID);
        bytes memory outerCd = abi.encodeCall(CounterAndProxy.incrementProxy, ());
        bytes memory innerCd = abi.encodeCall(Counter.increment, ());

        // Observed-gas keys: the outer (host) call attaches OUTER_CALL_GAS so the mock's nested
        // `{gas: PROXY_CALL_GAS}` site can still forward its full explicit gas.
        uint64 outerGas = _probeOutgoing(address(this), outerProxy, 0, outerCd, OUTER_CALL_GAS);
        uint64 innerGas = _probeOutgoing(address(cap), counterProxy, 0, innerCd);
        // Outer call: invoked via outerProxy by address(this) → source = (this, this L2), target = (cap, remote).
        bytes32 outerHash = _outgoingCallHash(address(this), address(cap), REMOTE_ROLLUP_ID, 0, outerGas, outerCd);
        // Top-level outer call executed on this L2 carries its own source pair, target rollup = ROLLUP_ID.
        bytes32 outerCallHash =
            _ccHash(NOT_STATIC_CALL, address(this), REMOTE_ROLLUP_ID, address(cap), TEST_ROLLUP_ID, 0, outerCd);
        // Reentrant call leaving this L2: L2 forces sourceRollupId = ROLLUP_ID, target = (counterL1, MAINNET).
        bytes32 innerHash = _outgoingCallHash(address(cap), counterL1, MAINNET, 0, innerGas, innerCd);
        // The sub-call run inside the reentrant frame executes on this L2 (target rollup = ROLLUP_ID).
        bytes32 subHash = _ccHash(NOT_STATIC_CALL, address(cap), MAINNET, counterL1, TEST_ROLLUP_ID, 0, innerCd);

        // The reentrant frame's own sub-call targets the codeless `counterL1` address; a call to a
        // codeless address succeeds returning "". The reentrant caller (`cap`) gets
        // `expectedOutgoingCalls[0].returnData` = abi.encode(1).
        bytes memory outgoingRet = abi.encode(uint256(1));

        // entry.incomingCalls holds ONLY the top-level outer call; the reentrant frame carries its own.
        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = _cc(address(cap), 0, outerCd, address(this), REMOTE_ROLLUP_ID);

        // The reentrant frame's sub-array (run by `_attemptNestedCall`).
        CrossChainCall[] memory frameCalls = new CrossChainCall[](1);
        frameCalls[0] = _cc(counterL1, 0, innerCd, address(cap), MAINNET);

        // Rolling hash: seed, CALL_BEGIN(outer), [NESTED_BEGIN(inner), CALL_BEGIN(sub),
        // CALL_END(true,""), NESTED_END], CALL_END(true,"").
        bytes32 h = _hEntryBeginL2(outerHash);
        h = _hCallBegin(h, outerCallHash);
        bytes32 rhAtFire = h; // `_rollingHash` at the instant the reentrant call fires
        h = _hNestedBegin(h, innerHash);
        h = _hCallBegin(h, subHash);
        h = _hCallEnd(h, true, "");
        bytes32 checkpoint = h;
        h = _hNestedEnd(h);
        h = _hCallEnd(h, true, "");

        ExpectedOutgoingCrossChainCall[] memory outgoing = new ExpectedOutgoingCrossChainCall[](1);
        outgoing[0] = ExpectedOutgoingCrossChainCall({
            expectedOutgoingHash: _expectedOutgoingHash(innerHash, rhAtFire),
            incomingCalls: frameCalls,
            rollingHash: checkpoint,
            success: true,
            returnData: outgoingRet
        });

        ExecutionEntry memory entry;
        entry.proxyEntryHash = outerHash;
        entry.incomingCalls = calls;
        entry.expectedOutgoingCalls = outgoing;
        entry.success = true;
        entry.returnData = "";
        entry.rollingHash = h;
        ExecutionEntry[] memory entries = new ExecutionEntry[](2);
        entries[0] = entry;
        entries[1] = abi.decode(abi.encode(entry), (ExecutionEntry));
        entries[1].expectedOutgoingCalls[0].returnData = abi.encode(uint256(2));
        _loadEntries(entries, new StaticExecutionEntryL2[](0));
        for (uint256 i; i < entries.length; ++i) {
            vm.expectEmit(true, false, false, true, address(manager));
            emit EEZL2.EntryExecuted(i, h, 1, 1);
            (bool ok,) = outerProxy.call{gas: OUTER_CALL_GAS}(outerCd);
            assertTrue(ok);
            assertEq(cap.counter(), i + 1);
            assertEq(cap.targetCounter(), i + 1, "each entry must use its own row zero");
            assertEq(manager.entryIndex(), i + 1);
        }
    }

    // ──────────────────────────────────────────────
    //  staticCrossChainCall — top-level pool
    // ──────────────────────────────────────────────

    function test_StaticLookup_Unauthorized() public {
        vm.expectRevert(EEZBase.UnauthorizedProxy.selector);
        manager.staticCrossChainCall(address(this), "");
    }

    function test_StaticLookup_TopLevelSuccess() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory cd = abi.encodeCall(ViewTargetL2.getValue, ());
        bytes memory payload = abi.encode(uint256(123));
        // Static lookup key: isStatic = true, source = (this caller, this L2), target = (target, remote).
        bytes32 h = _ccHash(IS_STATIC, address(this), TEST_ROLLUP_ID, address(target), REMOTE_ROLLUP_ID, 0, cd);

        StaticExecutionEntryL2[] memory lookups = new StaticExecutionEntryL2[](1);
        lookups[0].proxyEntryHash = h;
        lookups[0].returnData = payload;
        lookups[0].success = true;
        lookups[0].incomingCalls = new CrossChainCall[](0);
        lookups[0].rollingHash = bytes32(0);
        _loadEntries(new ExecutionEntry[](0), lookups);

        vm.prank(proxy);
        bytes memory res = manager.staticCrossChainCall(address(this), cd);
        assertEq(res, payload);
    }

    function test_StaticLookup_TopLevelFailedReverts() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory cd = abi.encodeCall(ViewTargetL2.getValue, ());
        bytes memory payload = hex"deadbeef";
        bytes32 h = _ccHash(IS_STATIC, address(this), TEST_ROLLUP_ID, address(target), REMOTE_ROLLUP_ID, 0, cd);

        StaticExecutionEntryL2[] memory lookups = new StaticExecutionEntryL2[](2);
        lookups[0].proxyEntryHash = h;
        lookups[0].returnData = payload;
        lookups[0].success = false;
        lookups[0].incomingCalls = new CrossChainCall[](0);
        lookups[0].rollingHash = bytes32(0);
        lookups[1].proxyEntryHash = h;
        lookups[1].success = true;
        lookups[1].incomingCalls = new CrossChainCall[](0);
        lookups[1].returnData = abi.encode(uint256(99));
        _loadEntries(new ExecutionEntry[](0), lookups);

        vm.prank(proxy);
        vm.expectRevert(payload);
        manager.staticCrossChainCall(address(this), cd);
    }

    function test_StaticLookup_TopLevelHashMismatch() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory cd = abi.encodeCall(ViewTargetL2.getValue, ());
        bytes32 h = _ccHash(IS_STATIC, address(this), TEST_ROLLUP_ID, address(target), REMOTE_ROLLUP_ID, 0, cd);

        StaticExecutionEntryL2[] memory lookups = new StaticExecutionEntryL2[](1);
        lookups[0].proxyEntryHash = h;
        lookups[0].returnData = "";
        lookups[0].success = true;
        lookups[0].incomingCalls = new CrossChainCall[](0);
        lookups[0].rollingHash = keccak256("wrong"); // no sub-calls → computed 0 != wrong
        _loadEntries(new ExecutionEntry[](0), lookups);

        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(EEZL2.EntryNotFound.selector, h, uint64(0)));
        manager.staticCrossChainCall(address(this), cd);
    }

    function test_StaticLookup_TopLevelNoMatch() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        _loadEntries(new ExecutionEntry[](0), new StaticExecutionEntryL2[](0));

        bytes memory cd = abi.encodeCall(ViewTargetL2.getValue, ());
        bytes32 hash = _ccHash(true, address(this), TEST_ROLLUP_ID, address(target), REMOTE_ROLLUP_ID, 0, cd);
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(EEZL2.EntryNotFound.selector, hash, uint64(0)));
        manager.staticCrossChainCall(address(this), cd);
    }

    /// Top-level lookup carrying a real static sub-call: `_processStaticIncomingCalls` runs it
    /// and folds its result into the verified rolling hash.
    function test_StaticLookup_TopLevelWithSubCall() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        target.setValue(55);

        bytes memory subData = abi.encodeCall(ViewTargetL2.getValue, ());
        bytes memory subRet = abi.encode(uint256(55));
        bytes32 subHash = _hStatic(bytes32(0), true, subRet);

        bytes memory cd = abi.encodeCall(ViewTargetL2.getValue, ());
        bytes memory payload = abi.encode(uint256(999));
        bytes32 h = _ccHash(IS_STATIC, address(this), TEST_ROLLUP_ID, address(target), REMOTE_ROLLUP_ID, 0, cd);

        CrossChainCall[] memory subCalls = new CrossChainCall[](1);
        subCalls[0] = CrossChainCall({
            gas: 0,
            revertNextNCalls: 0,
            isStatic: true,
            sourceAddress: address(target),
            sourceRollupId: REMOTE_ROLLUP_ID,
            targetAddress: address(target),
            value: 0,
            data: subData
        });

        StaticExecutionEntryL2[] memory lookups = new StaticExecutionEntryL2[](1);
        lookups[0].proxyEntryHash = h;
        lookups[0].returnData = payload;
        lookups[0].success = true;
        lookups[0].incomingCalls = subCalls;
        lookups[0].rollingHash = subHash;
        _loadEntries(new ExecutionEntry[](0), lookups);

        vm.prank(proxy);
        bytes memory res = manager.staticCrossChainCall(address(this), cd);
        assertEq(res, payload);
    }

    /// Static sub-call whose source proxy was never deployed reverts StaticCallProxyNotDeployed.
    function test_StaticLookup_SubCallProxyNotDeployed() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory cd = abi.encodeCall(ViewTargetL2.getValue, ());
        bytes32 h = _ccHash(IS_STATIC, address(this), TEST_ROLLUP_ID, address(target), REMOTE_ROLLUP_ID, 0, cd);
        address undeployedSource = address(0xDEAD);
        address undeployedProxy = manager.computeCrossChainProxyAddress(undeployedSource, REMOTE_ROLLUP_ID);

        CrossChainCall[] memory subCalls = new CrossChainCall[](1);
        subCalls[0] = CrossChainCall({
            gas: 0,
            revertNextNCalls: 0,
            isStatic: true,
            sourceAddress: undeployedSource,
            sourceRollupId: REMOTE_ROLLUP_ID,
            targetAddress: address(target),
            value: 0,
            data: cd
        });

        StaticExecutionEntryL2[] memory lookups = new StaticExecutionEntryL2[](1);
        lookups[0].proxyEntryHash = h;
        lookups[0].returnData = "";
        lookups[0].success = true;
        lookups[0].incomingCalls = subCalls;
        lookups[0].rollingHash = bytes32(0);
        _loadEntries(new ExecutionEntry[](0), lookups);

        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(EEZBase.StaticCallProxyNotDeployed.selector, undeployedProxy));
        manager.staticCrossChainCall(address(this), cd);
    }

    /// Static sub-call not marked `isStatic` reverts NonStaticSubCall — the declared flag must match
    /// the unconditional read-only dispatch. A sub-call carrying value reverts StaticCallWithValue.
    function test_StaticLookup_SubCallNotStaticOrWithValueReverts() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory cd = abi.encodeCall(ViewTargetL2.getValue, ());
        bytes32 h = _ccHash(IS_STATIC, address(this), TEST_ROLLUP_ID, address(target), REMOTE_ROLLUP_ID, 0, cd);

        CrossChainCall[] memory subCalls = new CrossChainCall[](1);
        subCalls[0] = CrossChainCall({
            gas: 0,
            revertNextNCalls: 0,
            isStatic: false,
            sourceAddress: address(target),
            sourceRollupId: REMOTE_ROLLUP_ID,
            targetAddress: address(target),
            value: 0,
            data: cd
        });

        StaticExecutionEntryL2[] memory lookups = new StaticExecutionEntryL2[](1);
        lookups[0].proxyEntryHash = h;
        lookups[0].success = true;
        lookups[0].incomingCalls = subCalls;
        _loadEntries(new ExecutionEntry[](0), lookups);

        vm.prank(proxy);
        vm.expectRevert(EEZBase.NonStaticSubCall.selector);
        manager.staticCrossChainCall(address(this), cd);

        subCalls[0].isStatic = true;
        subCalls[0].value = 1;
        lookups[0].incomingCalls = subCalls;
        _loadEntries(new ExecutionEntry[](0), lookups);

        vm.prank(proxy);
        vm.expectRevert(EEZBase.StaticCallWithValue.selector);
        manager.staticCrossChainCall(address(this), cd);
    }

    /// A static sub-call carrying a `revertNextNCalls` span reverts StaticCallWithRevertSpan —
    /// static resolution has no state to roll back.
    function test_StaticLookup_SubCallWithRevertSpanReverts() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory cd = abi.encodeCall(ViewTargetL2.getValue, ());
        bytes32 h = _ccHash(IS_STATIC, address(this), TEST_ROLLUP_ID, address(target), REMOTE_ROLLUP_ID, 0, cd);

        CrossChainCall[] memory subCalls = new CrossChainCall[](1);
        subCalls[0] = CrossChainCall({
            gas: 0,
            revertNextNCalls: 1,
            isStatic: true,
            sourceAddress: address(target),
            sourceRollupId: REMOTE_ROLLUP_ID,
            targetAddress: address(target),
            value: 0,
            data: cd
        });

        StaticExecutionEntryL2[] memory lookups = new StaticExecutionEntryL2[](1);
        lookups[0].proxyEntryHash = h;
        lookups[0].success = true;
        lookups[0].incomingCalls = subCalls;
        _loadEntries(new ExecutionEntry[](0), lookups);

        vm.prank(proxy);
        vm.expectRevert(EEZBase.StaticCallWithRevertSpan.selector);
        manager.staticCrossChainCall(address(this), cd);
    }

    // ──────────────────────────────────────────────
    //  staticCrossChainCall — nested inside execution
    // ──────────────────────────────────────────────

    /// An entry whose call performs a cross-chain STATICCALL resolves through the active entry's
    /// unified `expectedOutgoingCalls` (a static-keyed `success == true` element) via the proxy's
    /// static-context detection.
    function test_StaticLookup_NestedInsideExecution() public {
        _nestedStaticLookup(false, false);
    }

    function test_StaticLookup_NestedRetriesAfterLocalWrites() public {
        _nestedStaticLookup(true, false);
    }

    function test_StaticLookup_NestedRetriesPreserveCachedReverts() public {
        _nestedStaticLookup(true, true);
    }

    function _nestedStaticLookup(bool retry, bool failAtOne) internal {
        StaticReaderL2 reader = new StaticReaderL2();

        // Inner: a proxy on this L2 for a remote view target.
        address innerRemote = address(0xC0FFEE);
        address innerProxy = manager.createCrossChainProxy(innerRemote, MAINNET);
        bytes memory innerData = abi.encodeWithSignature("getValue()");
        uint256 innerResult = 77;
        bytes memory payload = abi.encode(innerResult);
        // Nested static read key: isStatic = true, source = (reader, this L2), target = (innerRemote, MAINNET).
        bytes32 innerHash = _ccHash(IS_STATIC, address(reader), TEST_ROLLUP_ID, innerRemote, MAINNET, 0, innerData);

        // Outer call: reader.readUint(innerProxy, innerData) → returns the decoded uint.
        bytes memory outerData = retry
            ? abi.encodeCall(StaticRetryReader.readAroundWrites, (innerProxy, innerData, failAtOne))
            : abi.encodeCall(StaticReaderL2.readUint, (innerProxy, innerData));
        address outerProxy = manager.createCrossChainProxy(address(reader), REMOTE_ROLLUP_ID);
        // Top-level mutable key folds the observed callGas; the nested STATIC read folds callGas = 0.
        uint64 callGas = _probeOutgoing(address(0xD00D), outerProxy, 0, outerData);
        bytes32 outerHash = _outgoingCallHash(address(0xD00D), address(reader), REMOTE_ROLLUP_ID, 0, callGas, outerData);
        // Top-level outer call executed on this L2 (target rollup = ROLLUP_ID).
        bytes32 outerCallHash =
            _ccHash(NOT_STATIC_CALL, address(0xD00D), REMOTE_ROLLUP_ID, address(reader), TEST_ROLLUP_ID, 0, outerData);

        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = _cc(address(reader), 0, outerData, address(0xD00D), REMOTE_ROLLUP_ID);

        // The static read fires while inside the outer call: `_rollingHash` = seed → CALL_BEGIN(outer).
        bytes32 rhAtRead = _hCallBegin(_hEntryBeginL2(outerHash), outerCallHash);

        ExpectedOutgoingCrossChainCall[] memory outgoing =
            new ExpectedOutgoingCrossChainCall[](retry ? (failAtOne ? 3 : 2) : 1);
        outgoing[0] = ExpectedOutgoingCrossChainCall({
            expectedOutgoingHash: _expectedOutgoingHash(innerHash, rhAtRead),
            incomingCalls: new CrossChainCall[](0), // no sub-calls; the read returns the pre-computed payload
            rollingHash: bytes32(0), // untagged static hash of an empty sub-array
            success: true,
            returnData: payload
        });
        if (retry) {
            CrossChainCall[] memory callbacks = new CrossChainCall[](1);
            callbacks[0] = _cc(address(reader), 0, abi.encodeWithSignature("rate()"), innerRemote, MAINNET);
            callbacks[0].isStatic = true;
            // A matching cached revert is terminal even with a later successful candidate.
            // At rate 2 the failed rate-1 candidate must instead be skipped by its hash.
            for (uint256 i; i < outgoing.length; i++) {
                uint256 rate = i == 1 ? 2 : 1;
                outgoing[i].expectedOutgoingHash = outgoing[0].expectedOutgoingHash;
                outgoing[i].incomingCalls = callbacks;
                outgoing[i].rollingHash = _hStatic(bytes32(0), true, abi.encode(rate));
                outgoing[i].success = !(failAtOne && i == 0);
                outgoing[i].returnData = abi.encode(rate);
            }
        }

        // Outer call returns abi.encode(uint256(77)).
        bytes32 h = _rhSingle(outerHash, outerCallHash, true, abi.encode(innerResult));

        ExecutionEntry memory entry;
        entry.proxyEntryHash = outerHash;
        entry.incomingCalls = calls;
        entry.expectedOutgoingCalls = outgoing;
        entry.success = true;
        entry.returnData = "";
        entry.rollingHash = h;
        _loadSingle(entry);

        // Invoke from 0xD00D so the consumed hash matches the entry's proxyEntryHash, whose
        // bound sourceAddress is 0xD00D.
        vm.prank(address(0xD00D));
        (bool ok,) = outerProxy.call{gas: CALL_GAS}(outerData);
        assertTrue(ok, "entry with nested static read must commit");
    }

    /// A reverted (success = false) nested row is delivered only when its checkpoint matches:
    /// a wrong checkpoint is skipped and the miss folds CALL_NOT_FOUND; the right one delivers its revert.
    function test_RevertedNestedRowMustMatchItsCheckpoint() public {
        StaticReaderL2 reader = new StaticReaderL2();
        address innerTarget = address(0xC011);
        address innerProxy = manager.createCrossChainProxy(innerTarget, MAINNET);
        bytes memory query = hex"12345678";
        bytes memory cd = abi.encodeCall(reader.observe, (innerProxy, query, false));
        address proxy = manager.createCrossChainProxy(address(reader), REMOTE_ROLLUP_ID);
        bytes32 key = _outgoingCallHash(address(this), address(reader), REMOTE_ROLLUP_ID, 0, 0, cd);
        CrossChainCall memory call = _cc(address(reader), 0, cd, address(this), REMOTE_ROLLUP_ID);
        bytes32 atFire = _hCallBegin(_hEntryBeginL2(key), _incomingCallHash(call));
        bytes32 inner = _outgoingCallHash(address(reader), innerTarget, MAINNET, 0, 0, query);
        ExecutionEntry memory entry = _buildSimpleEntry(key, call, "", bytes32(0));
        entry.expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](1);
        entry.expectedOutgoingCalls[0].expectedOutgoingHash = _expectedOutgoingHash(inner, atFire);
        entry.expectedOutgoingCalls[0].success = false;
        entry.expectedOutgoingCalls[0].returnData = hex"abcd";
        // A bad candidate is skipped. Exhaustion returns empty bytes and folds one miss.
        entry.expectedOutgoingCalls[0].rollingHash = keccak256("wrong checkpoint");
        entry.rollingHash = _hCallEnd(_hCallNotFound(atFire, inner), true, abi.encode(true, bytes("")));
        _loadSingle(entry);
        (bool ok,) = proxy.call(cd);
        assertTrue(ok);
        // The valid candidate's cached revert rolls back its own folds and is caught by observe().
        entry.expectedOutgoingCalls[0].rollingHash = _hNestedBegin(atFire, inner);
        entry.rollingHash = _hCallEnd(atFire, true, abi.encode(false, bytes(hex"abcd")));
        _loadSingle(entry);
        (ok,) = proxy.call(cd);
        assertTrue(ok);
    }

    /// A row consumed inside a `revertNextNCalls` span stays consumed (ContextResult carries the cursor),
    /// so a later nested static read with the same key resolves to the row after it.
    function test_StaticScanResumesAfterRowConsumedInsideRollbackSpan() public {
        StaticReaderL2 reader = new StaticReaderL2();
        address innerTarget = address(0xC011);
        address innerProxy = manager.createCrossChainProxy(innerTarget, MAINNET);
        address proxy = manager.createCrossChainProxy(address(reader), REMOTE_ROLLUP_ID);
        bytes memory query = hex"12345678";
        bytes memory trigger = hex"aabb";
        bytes32 key = _outgoingCallHash(address(this), address(reader), REMOTE_ROLLUP_ID, 0, 0, trigger);
        CrossChainCall[] memory calls = new CrossChainCall[](2);
        calls[0] = _cc(
            address(reader),
            0,
            abi.encodeCall(reader.observe, (innerProxy, query, false)),
            address(this),
            REMOTE_ROLLUP_ID
        );
        calls[1] = _cc(
            address(reader),
            0,
            abi.encodeCall(reader.observe, (innerProxy, query, true)),
            address(this),
            REMOTE_ROLLUP_ID
        );
        calls[0].revertNextNCalls = 1;
        ExpectedOutgoingCrossChainCall[] memory rows = new ExpectedOutgoingCrossChainCall[](3);
        bytes32 atFire = _hCallBegin(_hEntryBeginL2(key), _incomingCallHash(calls[0]));
        bytes32 outgoing = _outgoingCallHash(address(reader), innerTarget, MAINNET, 0, 0, query);
        rows[1].expectedOutgoingHash = _expectedOutgoingHash(outgoing, atFire);
        rows[1].success = true;
        rows[1].rollingHash = _hNestedBegin(atFire, outgoing);
        bytes32 h = _hCallEnd(_hNestedEnd(rows[1].rollingHash), true, abi.encode(true, bytes("")));
        h = _hCallBegin(h, _incomingCallHash(calls[1]));
        bytes32 readKey =
            _expectedOutgoingHash(_ccHash(true, address(reader), TEST_ROLLUP_ID, innerTarget, MAINNET, 0, query), h);
        rows[0].expectedOutgoingHash = readKey;
        rows[0].success = true;
        rows[0].returnData = hex"01";
        rows[2].expectedOutgoingHash = readKey;
        rows[2].success = true;
        rows[2].returnData = hex"02";
        ExecutionEntry memory entry = _buildNoCalls(key, "");
        entry.incomingCalls = calls;
        entry.expectedOutgoingCalls = rows;
        entry.rollingHash = _hCallEnd(h, true, abi.encode(true, bytes(hex"02")));
        _loadSingle(entry);
        vm.expectEmit(true, false, false, true, address(manager));
        emit EEZL2.EntryExecuted(0, entry.rollingHash, 2, 2);
        (bool ok,) = proxy.call(trigger);
        assertTrue(ok);
        assertEq(manager.entryIndex(), 1);
    }

    /// A nested static read with no matching outgoing row reverts EntryNotFound inside the call; it never
    /// falls back to the pool (whose rows would answer a top-level read), and the miss is folded via CALL_END.
    function test_StaticLookup_NestedNoMatch() public {
        StaticReaderL2 reader = new StaticReaderL2();
        address innerRemote = address(0xC0FFEE);
        address innerProxy = manager.createCrossChainProxy(innerRemote, MAINNET);
        bytes memory innerData = abi.encodeWithSignature("getValue()");

        // Outer call performs the static read but NO expectedOutgoing entry is provided → revert inside.
        bytes memory outerData = abi.encodeCall(reader.observe, (innerProxy, innerData, true));
        address outerProxy = manager.createCrossChainProxy(address(reader), REMOTE_ROLLUP_ID);
        uint64 callGas = _probeOutgoing(address(0xD00D), outerProxy, 0, outerData);
        bytes32 outerHash = _outgoingCallHash(address(0xD00D), address(reader), REMOTE_ROLLUP_ID, 0, callGas, outerData);
        bytes32 outerCallHash =
            _ccHash(NOT_STATIC_CALL, address(0xD00D), REMOTE_ROLLUP_ID, address(reader), TEST_ROLLUP_ID, 0, outerData);

        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = _cc(address(reader), 0, outerData, address(0xD00D), REMOTE_ROLLUP_ID);

        ExecutionEntry memory entry;
        entry.proxyEntryHash = outerHash;
        entry.incomingCalls = calls;
        entry.expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](0);
        entry.success = true;
        entry.returnData = "";
        bytes32 innerKey = _ccHash(true, address(reader), TEST_ROLLUP_ID, innerRemote, MAINNET, 0, innerData);
        bytes memory miss = abi.encodeWithSelector(EEZL2.EntryNotFound.selector, innerKey, uint64(0));
        entry.rollingHash = _rhSingle(outerHash, outerCallHash, true, abi.encode(false, miss));
        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0] = entry;
        StaticExecutionEntryL2[] memory statics = new StaticExecutionEntryL2[](2);
        for (uint256 i; i < 2; ++i) {
            statics[i].expectedEntryIndex = i;
            statics[i].proxyEntryHash = innerKey;
            statics[i].success = true;
            statics[i].returnData = hex"abcd";
        }
        _loadEntries(entries, statics);
        vm.prank(address(reader));
        (bool found, bytes memory answer) = innerProxy.staticcall(innerData);
        assertTrue(found);
        assertEq(answer, hex"abcd");

        vm.prank(address(0xD00D));
        (bool ok,) = outerProxy.call{gas: CALL_GAS}(outerData);
        assertTrue(ok, "nested lookup must return the exact entry-scoped miss");
        assertEq(manager.entryIndex(), 1);
    }

    // ──────────────────────────────────────────────
    //  Reentrant (outgoing) no-match → CALL_NOT_FOUND
    // ──────────────────────────────────────────────

    /// A reentrant call with no matching `expectedOutgoingCalls` element folds CALL_NOT_FOUND into the
    /// rolling hash (and returns "" to the caller). Pinning the entry's hash to the CALL_NOT_FOUND fold
    /// proves the path: the entry verifies and commits.
    function test_NestedReentrant_NoMatch_CallNotFound() public {
        OutgoingForwarderL2 fwd = new OutgoingForwarderL2();
        address innerRemote = address(0xC0FFEE);
        address innerProxy = manager.createCrossChainProxy(innerRemote, MAINNET);
        bytes memory innerData = "";

        address outerProxy = manager.createCrossChainProxy(address(fwd), REMOTE_ROLLUP_ID);
        bytes memory outerData = abi.encodeCall(OutgoingForwarderL2.fire, (innerProxy, innerData));

        // Observed-gas keys: outer host attaches OUTER_CALL_GAS, the mock's inner site PROXY_CALL_GAS.
        uint64 outerGas = _probeOutgoing(address(this), outerProxy, 0, outerData, OUTER_CALL_GAS);
        uint64 innerGas = _probeOutgoing(address(fwd), innerProxy, 0, innerData);
        bytes32 outerHash = _outgoingCallHash(address(this), address(fwd), REMOTE_ROLLUP_ID, 0, outerGas, outerData);
        bytes32 outerCallHash =
            _ccHash(NOT_STATIC_CALL, address(this), REMOTE_ROLLUP_ID, address(fwd), TEST_ROLLUP_ID, 0, outerData);
        // Reentrant call leaving this L2: source forced to ROLLUP_ID, target (innerRemote, MAINNET).
        bytes32 innerHash = _outgoingCallHash(address(fwd), innerRemote, MAINNET, 0, innerGas, innerData);

        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = _cc(address(fwd), 0, outerData, address(this), REMOTE_ROLLUP_ID);

        bytes32 h = _hEntryBeginL2(outerHash);
        h = _hCallBegin(h, outerCallHash);
        h = _hCallNotFound(h, innerHash);
        h = _hCallEnd(h, true, abi.encode(uint256(9)));

        ExecutionEntry memory entry;
        entry.proxyEntryHash = outerHash;
        entry.incomingCalls = calls;
        entry.expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](0); // no match
        entry.success = true;
        entry.returnData = "";
        entry.rollingHash = h;
        _loadSingle(entry);

        (bool ok,) = outerProxy.call{gas: OUTER_CALL_GAS}(outerData);
        assertTrue(ok, "no-match reentrant folds CALL_NOT_FOUND; entry hash matches and commits");
    }

    // ──────────────────────────────────────────────
    //  Incoming static call inside an entry
    // ──────────────────────────────────────────────

    /// An entry whose top-level incoming call is `isStatic` dispatches via STATICCALL (read-only),
    /// reading `target.getValue()`. Covers the static branch of `_processIncomingCalls`.
    function test_IncomingStaticCall_InsideEntry() public {
        target.setValue(55);
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory cd = abi.encodeCall(ViewTargetL2.getValue, ());
        uint64 callGas = _probeOutgoing(address(this), proxy, 0, cd);
        bytes32 proxyEntryHash = _outgoingCallHash(address(this), address(target), REMOTE_ROLLUP_ID, 0, callGas, cd);
        bytes32 staticCallHash =
            _ccHash(IS_STATIC, address(this), REMOTE_ROLLUP_ID, address(target), TEST_ROLLUP_ID, 0, cd);

        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = CrossChainCall({
            gas: 0,
            revertNextNCalls: 0,
            isStatic: true,
            sourceAddress: address(this),
            sourceRollupId: REMOTE_ROLLUP_ID,
            targetAddress: address(target),
            value: 0,
            data: cd
        });
        bytes32 h =
            _hCallEnd(_hCallBegin(_hEntryBeginL2(proxyEntryHash), staticCallHash), true, abi.encode(uint256(55)));

        ExecutionEntry memory entry;
        entry.proxyEntryHash = proxyEntryHash;
        entry.incomingCalls = calls;
        entry.expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](0);
        entry.success = true;
        entry.returnData = "";
        entry.rollingHash = h;
        _loadSingle(entry);

        (bool ok,) = proxy.call{gas: CALL_GAS}(cd);
        assertTrue(ok, "static incoming call dispatches via STATICCALL and reads getValue()");
        assertEq(target.value(), 55);
    }

    /// A static incoming call carrying non-zero value is malformed → `StaticCallWithValue`.
    function test_IncomingStaticCall_WithValueReverts() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory cd = abi.encodeCall(ViewTargetL2.getValue, ());
        uint64 callGas = _probeOutgoing(address(this), proxy, 0, cd);
        bytes32 proxyEntryHash = _outgoingCallHash(address(this), address(target), REMOTE_ROLLUP_ID, 0, callGas, cd);

        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = CrossChainCall({
            gas: 0,
            revertNextNCalls: 0,
            isStatic: true,
            sourceAddress: address(this),
            sourceRollupId: REMOTE_ROLLUP_ID,
            targetAddress: address(target),
            value: 1, // static + value → reject
            data: cd
        });
        ExecutionEntry memory entry;
        entry.proxyEntryHash = proxyEntryHash;
        entry.incomingCalls = calls;
        entry.expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](0);
        entry.success = true;
        entry.returnData = "";
        entry.rollingHash = bytes32(0); // unreached
        _loadSingle(entry);

        (bool ok, bytes memory ret) = proxy.call{gas: CALL_GAS}(cd);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(EEZBase.StaticCallWithValue.selector));
    }

    // ──────────────────────────────────────────────
    //  RevertSpanOutOfBounds
    // ──────────────────────────────────────────────

    /// A `revertNextNCalls` span overrunning its call array reverts `RevertSpanOutOfBounds`.
    function test_RevertSpanOutOfBounds() public {
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes memory cd = abi.encodeCall(ViewTargetL2.setValue, (1));
        uint64 callGas = _probeOutgoing(address(this), proxy, 0, cd);
        bytes32 proxyEntryHash = _outgoingCallHash(address(this), address(target), REMOTE_ROLLUP_ID, 0, callGas, cd);

        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = CrossChainCall({
            gas: 0,
            revertNextNCalls: 2, // span of 2 overruns the single-element array
            isStatic: false,
            sourceAddress: address(this),
            sourceRollupId: REMOTE_ROLLUP_ID,
            targetAddress: address(target),
            value: 0,
            data: cd
        });
        ExecutionEntry memory entry;
        entry.proxyEntryHash = proxyEntryHash;
        entry.incomingCalls = calls;
        entry.expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](0);
        entry.success = true;
        entry.returnData = "";
        entry.rollingHash = bytes32(0); // unreached
        _loadSingle(entry);

        (bool ok, bytes memory ret) = proxy.call{gas: CALL_GAS}(cd);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(EEZL2.RevertSpanOutOfBounds.selector, uint256(0), uint256(2), uint256(1)));
    }
}

contract RejectEther {
    // No payable receive/fallback → any value transfer reverts.
}
