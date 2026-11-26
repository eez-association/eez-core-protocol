// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.t.sol";
import {EEZ} from "../src/EEZ.sol";
import {EEZBase} from "../src/base/EEZBase.sol";
import {
    ExecutionEntry,
    StaticExecutionEntry,
    ExpectedRootPerRollup,
    ExpectedL1ToL2Call,
    L2ToL1Call
} from "../src/interfaces/IEEZ.sol";

contract EmptyTableProbe {
    bool public called;
    bool public success;
    bytes public result;

    function probe(address proxy, bool readOnly) external {
        called = true;
        if (readOnly) (success, result) = proxy.staticcall(hex"12345678");
        else (success, result) = proxy.call(hex"12345678");
    }
}

contract EEZEmptyExpectedCallsTest is Base {
    address internal entryProxy;
    bool internal hookRan;

    function setUp() public {
        setUpBase();
    }

    function executeMetaCrossChainTransactions() external {
        require(msg.sender == address(rollups), "only registry");
        hookRan = true;
        (bool ok,) = entryProxy.call("");
        require(ok, "entry failed");
    }

    function _run(uint256 mode, bool readOnly, bool commitNoMatch) internal {
        RollupHandle memory r = _makeRollup(bytes32(0));
        uint64 rid = uint64(r.id);
        EmptyTableProbe probe = new EmptyTableProbe();
        entryProxy = rollups.createCrossChainProxy(L2_REMOTE, rid);
        bytes memory data = abi.encodeCall(EmptyTableProbe.probe, (entryProxy, readOnly));
        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0] = _immediateEntry(rid, bytes32(0), bytes32(uint256(1)));
        if (mode != 0) {
            entries[0].proxyEntryHash = _ccHash(false, address(this), 0, L2_REMOTE, rid, 0, "");
        }
        entries[0].l2ToL1Calls = _oneCall(_call(L2_SENDER, rid, address(probe), 0, data));
        bytes32 h = _hCallBegin(
            _hEntryBegin(entries[0].rollupUpdates, entries[0].proxyEntryHash),
            _ccHash(false, L2_SENDER, rid, address(probe), 0, 0, data)
        );
        if (!readOnly && commitNoMatch) {
            h = _hCallNotFound(h, _ccHash(false, address(probe), 0, L2_REMOTE, rid, 0, hex"12345678"));
        }
        entries[0].rollingHash = _hCallEnd(h, true, "");

        if (!commitNoMatch && !readOnly) {
            vm.expectRevert(EEZ.AllImmediateL2TxsFailed.selector);
        }
        StaticExecutionEntry[] memory statics = _emptyStaticEntries();
        if (mode == 1 && readOnly) {
            statics = new StaticExecutionEntry[](1);
            statics[0].expectedRoots = new ExpectedRootPerRollup[](1);
            statics[0].expectedRoots[0] = ExpectedRootPerRollup(rid, bytes32(0));
            statics[0].destinationRollupId = rid;
            statics[0].proxyEntryHash = _ccHash(true, address(probe), 0, L2_REMOTE, rid, 0, hex"12345678");
            statics[0].success = true;
            statics[0].returnData = hex"abcd";
        }
        _postBatchOne(r, entries, statics, mode == 1 ? 0 : 1, 0);
        if (mode == 1 && readOnly) {
            vm.prank(address(probe));
            (bool found, bytes memory answer) = entryProxy.staticcall(hex"12345678");
            assertTrue(found);
            assertEq(answer, hex"abcd");
        }
        if (!commitNoMatch && !readOnly) {
            assertFalse(probe.called());
            assertEq(_getRollupState(rid), bytes32(0));
            return;
        }
        if (mode == 1) {
            (bool ok,) = entryProxy.call("");
            assertTrue(ok);
        }
        assertEq(hookRan, mode == 2);
        assertTrue(probe.called());
        assertEq(probe.success(), !readOnly);
        if (readOnly) assertEq(probe.result(), abi.encodeWithSelector(EEZBase.ExecutionNotFound.selector));
        else assertEq(probe.result(), bytes(""));
        assertEq(_getRollupState(rid), bytes32(uint256(1)));
    }

    function test_NestedStaticDestinationMustBelongToEntry() public {
        RollupHandle memory r = _makeRollup(bytes32(0));
        RollupHandle memory other = _makeRollup(bytes32(0));
        uint64 rid = uint64(r.id);
        EmptyTableProbe probe = new EmptyTableProbe();
        address proxy = rollups.createCrossChainProxy(L2_REMOTE, uint64(other.id));
        bytes memory data = abi.encodeCall(probe.probe, (proxy, true));
        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0] = _emptyImmediateEntry(rid);
        entries[0].l2ToL1Calls = _oneCall(_call(L2_SENDER, rid, address(probe), 0, data));
        entries[0].rollingHash = _oneCallHash(
            entries[0].rollupUpdates, bytes32(0), _ccHash(false, L2_SENDER, rid, address(probe), 0, 0, data), true, ""
        );
        rollups.postAndVerifyBatch(_twoRollupBatch(r.id, other.id, entries, _emptyStaticEntries(), 1, 0));
        assertTrue(probe.called());
        assertFalse(probe.success());
        assertEq(probe.result(), abi.encodeWithSelector(EEZ.ReentrantDestinationNotVerified.selector, uint64(other.id)));
    }

    function test_ImmediateEmptyCallTable() public {
        _run(0, false, true);
    }

    function test_QueuedEmptyCallTable() public {
        _run(1, false, true);
    }

    function test_MetaHookEmptyCallTable() public {
        _run(2, false, true);
    }

    function test_ImmediateEmptyStaticTable() public {
        _run(0, true, true);
    }

    function test_SpanRestoresCursorForFollowingStaticLookup() public {
        RollupHandle memory r = _makeRollup(bytes32(0));
        uint64 rid = uint64(r.id);
        EmptyTableProbe probe = new EmptyTableProbe();
        address proxy = rollups.createCrossChainProxy(L2_REMOTE, rid);
        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0] = _emptyImmediateEntry(rid);
        L2ToL1Call[] memory calls = new L2ToL1Call[](2);
        calls[0] = _call(L2_SENDER, rid, address(probe), 0, abi.encodeCall(probe.probe, (proxy, false)));
        calls[0].revertNextNCalls = 1;
        calls[1] = _call(L2_SENDER, rid, address(probe), 0, abi.encodeCall(probe.probe, (proxy, true)));
        entries[0].l2ToL1Calls = calls;
        bytes32 h =
            _hCallBegin(entries[0].rollingHash, _ccHash(false, L2_SENDER, rid, address(probe), 0, 0, calls[0].data));
        bytes32 outgoing = _ccHash(false, address(probe), 0, L2_REMOTE, rid, 0, hex"12345678");
        ExpectedL1ToL2Call[] memory rows = new ExpectedL1ToL2Call[](3);
        rows[1].expectedL1toL2Hash = _expectedL1toL2Hash(outgoing, h);
        rows[1].success = true;
        rows[1].rollingHash = _hNestedBegin(h, outgoing);
        h = _hCallEnd(_hNestedEnd(rows[1].rollingHash), true, "");
        h = _hCallBegin(h, _ccHash(false, L2_SENDER, rid, address(probe), 0, 0, calls[1].data));
        bytes32 staticKey = _expectedL1toL2Hash(_ccHash(true, address(probe), 0, L2_REMOTE, rid, 0, hex"12345678"), h);
        rows[0].expectedL1toL2Hash = staticKey;
        rows[0].success = true;
        rows[0].returnData = hex"01";
        rows[2].expectedL1toL2Hash = staticKey;
        rows[2].success = true;
        rows[2].returnData = hex"02";
        entries[0].expectedL1ToL2Calls = rows;
        entries[0].rollingHash = _hCallEnd(h, true, "");
        vm.expectEmit(true, false, false, true, address(rollups));
        emit EEZ.CallsReverted(0, 0, 1);
        _postBatchOne(r, entries, _emptyStaticEntries(), 1, 0);
        assertTrue(probe.success());
        assertEq(probe.result(), hex"02");
    }

    function test_QueuedEmptyStaticTable() public {
        _run(1, true, true);
    }

    function test_MetaHookEmptyStaticTable() public {
        _run(2, true, true);
    }

    function test_UncommittedNoMatchStillRejectsImmediateEntry() public {
        _run(0, false, false);
    }
}
