// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console} from "forge-std/Test.sol";
import {BaseL2} from "./BaseL2.t.sol";
import {EEZL2} from "../src/L2/EEZL2.sol";
import {GasMeter} from "./helpers/GasMeter.sol";
import {
    ExecutionEntry,
    StaticExecutionEntryL2,
    CrossChainCall,
    ExpectedOutgoingCrossChainCall
} from "../src/interfaces/IEEZL2.sol";

contract GasL2Sink {
    fallback() external {}
}

/// @notice Calls `proxy` `count` times, so a fixed driver call fires that many reentrant calls.
contract GasL2Repeater {
    function repeat(address proxy, uint256 count) external {
        for (uint256 i; i < count; i++) {
            (bool ok,) = proxy.call("");
            require(ok, "nested proxy call failed");
        }
    }
}

/// @notice L2 EVM execution gas only, with observed-gas hash keying disabled as in BaseL2.
///         Run with --isolate. Excludes L2 transaction fees, calldata/DA charges and proving.
///         Existing dispatch proxies are reused; measurements use vm.lastCallGas.
contract GasL2 is BaseL2 {
    GasMeter internal meter;
    address internal alice = address(0xA11CE);
    address internal remote = address(0xBEEF);
    address internal proxy;
    address internal incomingProxy;
    GasL2Sink internal sink;
    GasL2Repeater internal repeater;

    function setUp() public override {
        super.setUp();
        proxy = manager.createCrossChainProxy(remote, MAINNET);
        incomingProxy = manager.createCrossChainProxy(alice, MAINNET);
        sink = new GasL2Sink();
        repeater = new GasL2Repeater();
        meter = new GasMeter();
    }

    function _emit(string memory label, uint256 value) internal pure {
        console.log(string.concat("bench.l2.", label), value);
    }

    function _cool() internal {
        vm.cool(address(manager));
        vm.cool(address(sink));
        vm.cool(incomingProxy);
    }

    function _rows(uint256 n) internal pure returns (ExecutionEntry[] memory entries) {
        entries = new ExecutionEntry[](n);
        for (uint256 i; i < n; i++) {
            entries[i] = _buildNoCalls(keccak256(abi.encode(i)), abi.encode(uint256(42)));
        }
    }

    function _loadGas(
        ExecutionEntry[] memory entries,
        StaticExecutionEntryL2[] memory statics
    )
        internal
        returns (uint256)
    {
        _cool();
        return meter.measure(
            address(manager), SYSTEM_ADDRESS, abi.encodeCall(EEZL2.loadExecutionTable, (entries, statics)), false
        )
        .gasUsed;
    }

    function test_TableLoading() public {
        uint256[4] memory sizes = [uint256(0), 1, 2, 8];
        StaticExecutionEntryL2[] memory empty = new StaticExecutionEntryL2[](0);
        for (uint256 i; i < sizes.length; i++) {
            uint256 snapshot = vm.snapshotState();
            ExecutionEntry[] memory entries = _rows(sizes[i]);
            uint256 first = _loadGas(entries, empty);
            vm.roll(block.number + 1);
            uint256 repeat = _loadGas(entries, empty);
            _emit(string.concat("load.entries.", vm.toString(sizes[i]), ".first"), first);
            _emit(string.concat("load.entries.", vm.toString(sizes[i]), ".replacement"), repeat);
            assertTrue(vm.revertToStateAndDelete(snapshot));
        }
    }

    function test_OutgoingL2ToL1Scan() public {
        uint256[3] memory sizes = [uint256(1), 8, 32];
        bytes32 hash = _outgoingCallHash(alice, remote, MAINNET, 0, 0, "");
        for (uint256 i; i < sizes.length; i++) {
            uint256 snapshot = vm.snapshotState();
            ExecutionEntry[] memory entries = _rows(sizes[i]);
            entries[sizes[i] - 1] = _buildNoCalls(hash, abi.encode(uint256(42)));
            _loadEntries(entries, new StaticExecutionEntryL2[](0));
            _cool();
            GasMeter.Sample memory sample = meter.measure(proxy, alice, "", false);
            uint256 gasUsed = sample.gasUsed;
            assertEq(sample.data, abi.encode(uint256(42)));
            assertEq(manager.entryIndex(), sizes[i]);
            _emit(string.concat("outgoing.match_at_position.", vm.toString(sizes[i])), gasUsed);
            assertTrue(vm.revertToStateAndDelete(snapshot));
        }
    }

    function test_StaticLookup() public {
        uint256[3] memory sizes = [uint256(1), 8, 32];
        for (uint256 k; k < sizes.length; k++) {
            StaticExecutionEntryL2[] memory entries = new StaticExecutionEntryL2[](sizes[k]);
            for (uint256 i; i < sizes[k]; i++) {
                entries[i].proxyEntryHash = _ccHash(IS_STATIC, alice, TEST_ROLLUP_ID, remote, MAINNET, 0, abi.encode(i));
                entries[i].success = true;
                entries[i].returnData = abi.encode(uint256(42));
                entries[i].incomingCalls = new CrossChainCall[](0);
            }
            _loadEntries(new ExecutionEntry[](0), entries);
            bytes memory data = abi.encode(sizes[k] - 1);
            _cool();
            GasMeter.Sample memory sample = meter.measure(proxy, alice, data, true);
            uint256 gasUsed = sample.gasUsed;
            assertEq(sample.data, abi.encode(uint256(42)));
            _emit(string.concat("static.match_at_position.", vm.toString(sizes[k])), gasUsed);
        }
    }

    function _incomingRows(uint256 n) internal view returns (ExecutionEntry[] memory entries) {
        CrossChainCall memory call = _cc(address(sink), 0, hex"12345678", alice, MAINNET);
        bytes32 hash = _incomingCallHash(call);
        entries = new ExecutionEntry[](1);
        entries[0] = _buildSimpleEntry(hash, call, "", bytes32(0));
        entries[0].incomingCalls = new CrossChainCall[](n);
        bytes32 rolling = _hEntryBeginL2(hash);
        for (uint256 i; i < n; i++) {
            entries[0].incomingCalls[i] = call;
            rolling = _hCallEnd(_hCallBegin(rolling, hash), true, "");
        }
        entries[0].rollingHash = rolling;
    }

    function test_IncomingL1ToL2Delivery() public {
        uint256 previous;
        for (uint256 n = 1; n <= 2; n++) {
            uint256 snapshot = vm.snapshotState();
            ExecutionEntry[] memory entries = _incomingRows(n);
            StaticExecutionEntryL2[] memory empty = new StaticExecutionEntryL2[](0);
            vm.prank(SYSTEM_ADDRESS);
            manager.executeIncomingCrossChainCall(entries, empty);
            vm.roll(block.number + 1);
            _cool();
            uint256 gasUsed =
                meter.measure(
                address(manager),
                SYSTEM_ADDRESS,
                abi.encodeCall(EEZL2.executeIncomingCrossChainCall, (entries, empty)),
                false
            )
            .gasUsed;
            assertEq(manager.entryIndex(), 1);
            _emit(string.concat("incoming.delivery.", vm.toString(n), "_calls"), gasUsed);
            if (n == 2) _emit("incoming.extra_call", gasUsed - previous);
            previous = gasUsed;
            assertTrue(vm.revertToStateAndDelete(snapshot));
        }
    }

    // ── Candidate search: extra gas per rejected candidate before the valid one ──

    /// @dev Consumes alice's outgoing call against `entries` (rejected candidates first, the valid
    ///      one last) and checks that the valid one ran.
    function _consumeAllGas(ExecutionEntry[] memory entries) internal returns (uint256 gasUsed) {
        uint256 snapshot = vm.snapshotState();
        _loadEntries(entries, new StaticExecutionEntryL2[](0));
        _cool();
        vm.cool(address(repeater));
        GasMeter.Sample memory sample = meter.measure(proxy, alice, "", false);
        gasUsed = sample.gasUsed;
        assertEq(sample.data, abi.encode(uint256(42)));
        assertEq(manager.entryIndex(), entries.length, "valid candidate ran");
        assertTrue(vm.revertToStateAndDelete(snapshot));
    }

    function _sinkCall() internal view returns (CrossChainCall memory) {
        return _cc(address(sink), 0, hex"12345678", alice, MAINNET);
    }

    /// @dev Outgoing entry for alice's call running `calls`, with the matching rolling hash.
    function _outgoingEntry(CrossChainCall[] memory calls) internal view returns (ExecutionEntry memory entry) {
        bytes32 hash = _outgoingCallHash(alice, remote, MAINNET, 0, 0, "");
        entry = _buildNoCalls(hash, abi.encode(uint256(42)));
        entry.incomingCalls = calls;
        for (uint256 i; i < calls.length; i++) {
            entry.rollingHash = _hCallEnd(_hCallBegin(entry.rollingHash, _incomingCallHash(calls[i])), true, "");
        }
    }

    /// @dev `rejected` matching candidates with a wrong rolling hash (running `badCalls` sink calls each),
    ///      then the valid entry running one sink call.
    function _topLevelCandidates(
        uint256 rejected,
        uint256 badCalls
    )
        internal
        view
        returns (ExecutionEntry[] memory entries)
    {
        CrossChainCall[] memory bad = new CrossChainCall[](badCalls);
        for (uint256 i; i < badCalls; i++) {
            bad[i] = _sinkCall();
        }
        entries = new ExecutionEntry[](rejected + 1);
        for (uint256 i; i < rejected; i++) {
            entries[i] = _outgoingEntry(bad);
            entries[i].rollingHash = keccak256("rejected candidate");
        }
        CrossChainCall[] memory good = new CrossChainCall[](1);
        good[0] = _sinkCall();
        entries[rejected] = _outgoingEntry(good);
    }

    function test_TopLevelCandidateSearch() public {
        uint256 single = _consumeAllGas(_topLevelCandidates(0, 0));
        _emit("candidates.top_level.single", single);
        for (uint256 badCalls; badCalls < 2; badCalls++) {
            string memory kind = badCalls == 0 ? "no_call" : "1_call";
            uint256 one = _consumeAllGas(_topLevelCandidates(1, badCalls));
            uint256 four = _consumeAllGas(_topLevelCandidates(4, badCalls));
            _emit(string.concat("candidates.top_level.", kind, ".1_rejected"), one);
            _emit(string.concat("candidates.top_level.", kind, ".4_rejected"), four);
            _emit(string.concat("candidates.top_level.", kind, ".first_rejected"), one - single);
            _emit(string.concat("candidates.top_level.", kind, ".extra_rejected"), (four - one) / 3);
        }
    }

    /// @dev One outgoing reentrant call (fixed driver) whose key matches `rejected` rows with a wrong
    ///      checkpoint before the valid row. Rejected rows run `badCalls` sink calls; the valid row runs one.
    function _nestedCandidates(
        uint256 rejected,
        uint256 badCalls
    )
        internal
        view
        returns (ExecutionEntry[] memory entries)
    {
        CrossChainCall[] memory driver = new CrossChainCall[](1);
        driver[0] = _cc(address(repeater), 0, abi.encodeCall(GasL2Repeater.repeat, (proxy, 1)), alice, MAINNET);
        entries = new ExecutionEntry[](1);
        entries[0] = _outgoingEntry(driver);
        bytes32 fireHash = _hCallBegin(_hEntryBeginL2(entries[0].proxyEntryHash), _incomingCallHash(driver[0]));
        bytes32 nestedHash = _outgoingCallHash(address(repeater), remote, MAINNET, 0, 0, "");
        bytes32 key = _expectedOutgoingHash(nestedHash, fireHash);
        CrossChainCall[] memory good = new CrossChainCall[](1);
        good[0] = _sinkCall();
        bytes32 checkpoint =
            _hCallEnd(_hCallBegin(_hNestedBegin(fireHash, nestedHash), _incomingCallHash(good[0])), true, "");

        ExpectedOutgoingCrossChainCall[] memory rows = new ExpectedOutgoingCrossChainCall[](rejected + 1);
        for (uint256 i; i < rejected; i++) {
            rows[i] = ExpectedOutgoingCrossChainCall({
                expectedOutgoingHash: key,
                incomingCalls: badCalls == 0 ? new CrossChainCall[](0) : good,
                rollingHash: keccak256("rejected row"),
                success: true,
                returnData: ""
            });
        }
        rows[rejected] = ExpectedOutgoingCrossChainCall({
            expectedOutgoingHash: key, incomingCalls: good, rollingHash: checkpoint, success: true, returnData: ""
        });
        entries[0].expectedOutgoingCalls = rows;
        entries[0].rollingHash = _hCallEnd(_hNestedEnd(checkpoint), true, "");
    }

    function test_NestedCandidateSearch() public {
        uint256 single = _consumeAllGas(_nestedCandidates(0, 0));
        _emit("candidates.nested.single", single);
        for (uint256 badCalls; badCalls < 2; badCalls++) {
            string memory kind = badCalls == 0 ? "no_call" : "1_call";
            uint256 one = _consumeAllGas(_nestedCandidates(1, badCalls));
            uint256 four = _consumeAllGas(_nestedCandidates(4, badCalls));
            _emit(string.concat("candidates.nested.", kind, ".1_rejected"), one);
            _emit(string.concat("candidates.nested.", kind, ".4_rejected"), four);
            _emit(string.concat("candidates.nested.", kind, ".first_rejected"), one - single);
            _emit(string.concat("candidates.nested.", kind, ".extra_rejected"), (four - one) / 3);
        }
    }
}
