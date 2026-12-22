// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.t.sol";
import {BaseL2} from "./BaseL2.t.sol";
import {EEZ} from "../src/EEZ.sol";
import {EEZBase} from "../src/base/EEZBase.sol";
import {
    ExecutionEntry,
    ExpectedL1ToL2Call,
    StaticExecutionEntry,
    ExpectedRootPerRollup
} from "../src/interfaces/IEEZ.sol";
import {
    ExecutionEntry as L2Entry,
    CrossChainCall,
    ExpectedOutgoingCrossChainCall,
    StaticExecutionEntryL2
} from "../src/interfaces/IEEZL2.sol";

interface IRetryRate {
    function rate() external view returns (uint256);
}

/// @notice Ordinary contract execution can revert, then succeed after its caller changes state.
contract RemoteRateGate {
    error RateNotReady(uint256 rate);
    uint256 public successfulCalls;

    function read() external view returns (uint256) {
        uint256 currentRate = IRetryRate(msg.sender).rate();
        if (currentRate == 1) revert RateNotReady(currentRate);
        return currentRate;
    }

    function run() external returns (uint256) {
        uint256 currentRate = IRetryRate(msg.sender).rate();
        if (currentRate == 1) revert RateNotReady(currentRate);
        successfulCalls++;
        return currentRate;
    }
}

contract RemoteRateEcho {
    uint256 public successfulCalls;

    function run() external returns (uint256) {
        successfulCalls++;
        return IRetryRate(msg.sender).rate();
    }
}

interface IExpensiveRetryRate {
    function expensiveRate() external view returns (uint256);
}

contract ExpensiveCallbackQuote {
    function read() external view returns (uint256) {
        return IExpensiveRetryRate(msg.sender).expensiveRate();
    }
}

contract RetryRateCaller {
    address public immutable remote;
    uint256 public rate;
    bool public firstSucceeded;
    bool public retrySucceeded;
    bytes public firstResult;
    bytes public retryResult;

    constructor(address remote_) {
        remote = remote_;
    }

    function attemptTwice() external {
        rate = 1;
        (firstSucceeded, firstResult) = remote.call(abi.encodeCall(RemoteRateGate.run, ()));
        rate = 2;
        (retrySucceeded, retryResult) = remote.call(abi.encodeCall(RemoteRateGate.run, ()));
    }
}

contract GasSensitiveStaticRead {
    function read() external view returns (uint256) {
        return gasleft() < 400_000 ? 1 : 2;
    }
}

/// @notice Remote side of the parent-rollback example: `f()` calls back `getAmount()` and returns it.
interface IRemoteAmount {
    function f() external returns (uint256);
}

/// @notice Asks the remote for the amount twice. The first payment reverts after receiving the answer
///         (rolling back that nested call); the second credits the answer it receives.
contract NestedPaymentBatch {
    error FailedAfterward(uint256 answer);

    address public immutable remote;
    uint256 public amount;
    uint256 public credit;
    bytes public firstRevert;

    constructor(address remote_) {
        remote = remote_;
    }

    function getAmount() external view returns (uint256) {
        return amount;
    }

    function batch() external {
        amount = 100;
        try this.onePayment(true) {}
        catch (bytes memory reason) {
            firstRevert = reason;
        }
        amount = 5;
        this.onePayment(false);
    }

    function onePayment(bool failAfterward) external {
        uint256 answer = IRemoteAmount(remote).f();
        if (failAfterward) revert FailedAfterward(answer);
        credit += answer;
    }

    /// @notice Returns the remote answer, so it reaches the outer call's result.
    function relay() external returns (uint256) {
        amount = 5;
        return IRemoteAmount(remote).f();
    }

    /// @notice Calls the remote inside a frame that then reverts, erasing that frame's effects.
    function tryProbe() external {
        try this.probeThenRevert() {} catch {}
    }

    function probeThenRevert() external {
        (bool ok,) = remote.call(abi.encodeCall(IRemoteAmount.f, ()));
        revert FailedAfterward(ok ? 1 : 0);
    }
}

/// @dev Remote address whose proxy the application calls in the parent-rollback example.
address constant REMOTE_AMOUNT = address(0xF00D);

/// @notice Characterization tests: these assert current representational limitations,
///         not desired support or acceptance by a production prover.
contract EEZExpressivenessL2Test is BaseL2 {
    uint256 public rate;

    error ParentRevertedAfterSuccess(uint256 returnedRate);

    function callThenRevert(address proxy) external {
        uint256 returnedRate = RemoteRateEcho(proxy).run();
        revert ParentRevertedAfterSuccess(returnedRate);
    }

    function test_OrdinaryCallCanRevertThenSucceedAfterLocalWrite() public {
        RemoteRateGate gate = new RemoteRateGate();
        RetryRateCaller caller = new RetryRateCaller(address(gate));
        caller.attemptTwice();
        assertFalse(caller.firstSucceeded());
        assertEq(caller.firstResult(), abi.encodeWithSelector(RemoteRateGate.RateNotReady.selector, uint256(1)));
        assertTrue(caller.retrySucceeded());
        assertEq(caller.retryResult(), abi.encode(uint256(2)));
        assertEq(gate.successfulCalls(), 1);
    }

    function test_StaticRevertCanRetryAfterLocalWrite() public {
        address gate = address(new RemoteRateGate());
        bytes memory data = abi.encodeCall(RemoteRateGate.read, ());
        bytes memory expectedRevert = abi.encodeWithSelector(RemoteRateGate.RateNotReady.selector, uint256(1));
        rate = 1;
        (bool ok, bytes memory result) = gate.staticcall(data);
        assertFalse(ok);
        assertEq(result, expectedRevert);
        rate = 2;
        (ok, result) = gate.staticcall(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(2)));

        address proxy = manager.createCrossChainProxy(gate, REMOTE_ROLLUP_ID);
        bytes32 key = _ccHash(true, address(this), TEST_ROLLUP_ID, gate, REMOTE_ROLLUP_ID, 0, data);
        StaticExecutionEntryL2[] memory rows = new StaticExecutionEntryL2[](2);
        for (uint256 i; i < 2; i++) {
            rows[i].proxyEntryHash = key;
            rows[i].incomingCalls = new CrossChainCall[](1);
            rows[i].incomingCalls[0] =
                _cc(address(this), 0, abi.encodeCall(IRetryRate.rate, ()), gate, REMOTE_ROLLUP_ID);
            rows[i].incomingCalls[0].isStatic = true;
            rows[i].rollingHash = _hStatic(bytes32(0), true, abi.encode(i + 1));
            rows[i].success = i == 1;
            rows[i].returnData = i == 0 ? expectedRevert : abi.encode(uint256(2));
        }
        _loadEntries(new L2Entry[](0), rows);
        rate = 1;
        (ok, result) = proxy.staticcall(data);
        assertFalse(ok);
        assertEq(result, expectedRevert);
        rate = 2;
        (ok, result) = proxy.staticcall(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(2)));
        assertEq(manager.entryIndex(), 0);
    }

    function test_TopLevelRevertedCallReachesSuccessCandidateAfterLocalWrite() public {
        address gate = address(new RemoteRateGate());
        address proxy = manager.createCrossChainProxy(gate, REMOTE_ROLLUP_ID);
        bytes memory data = abi.encodeCall(RemoteRateGate.run, ());
        bytes32 key = _ccHash(false, address(this), TEST_ROLLUP_ID, gate, REMOTE_ROLLUP_ID, 0, data);
        CrossChainCall memory callback =
            _cc(address(this), 0, abi.encodeCall(IRetryRate.rate, ()), gate, REMOTE_ROLLUP_ID);
        callback.isStatic = true;
        L2Entry[] memory entries = new L2Entry[](2);
        for (uint256 i; i < 2; i++) {
            entries[i] =
                _buildSimpleEntry(key, callback, abi.encode(i + 1), _rhSingle(key, callback, true, abi.encode(i + 1)));
        }
        entries[0].success = false;
        entries[0].returnData = abi.encodeWithSelector(RemoteRateGate.RateNotReady.selector, uint256(1));
        _loadEntries(entries, new StaticExecutionEntryL2[](0));

        rate = 1;
        (bool ok, bytes memory result) = proxy.call(data);
        assertFalse(ok);
        assertEq(result, entries[0].returnData);
        assertEq(manager.entryIndex(), 0);

        rate = 2;
        (ok, result) = proxy.call(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(2)));
    }

    function test_NestedRevertedCallReachesSuccessCandidateAfterLocalWrite() public {
        address gate = address(new RemoteRateGate());
        address proxy = manager.createCrossChainProxy(gate, REMOTE_ROLLUP_ID);
        RetryRateCaller caller = new RetryRateCaller(proxy);
        CrossChainCall memory outer = _cc(
            address(caller), 0, abi.encodeCall(RetryRateCaller.attemptTwice, ()), address(0xA11CE), REMOTE_ROLLUP_ID
        );
        bytes32 key = _incomingCallHash(outer);
        bytes32 fireHash = _hCallBegin(_hEntryBeginL2(key), key);
        bytes32 innerHash = _ccHash(
            false, address(caller), TEST_ROLLUP_ID, gate, REMOTE_ROLLUP_ID, 0, abi.encodeCall(RemoteRateGate.run, ())
        );
        CrossChainCall[] memory callbacks = new CrossChainCall[](1);
        callbacks[0] = _cc(address(caller), 0, abi.encodeCall(IRetryRate.rate, ()), gate, REMOTE_ROLLUP_ID);
        callbacks[0].isStatic = true;
        L2Entry memory entry = _buildSimpleEntry(key, outer, "", _hCallEnd(fireHash, true, ""));
        entry.expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](2);
        for (uint256 i; i < 2; i++) {
            entry.expectedOutgoingCalls[i].expectedOutgoingHash = _expectedOutgoingHash(innerHash, fireHash);
            entry.expectedOutgoingCalls[i].incomingCalls = callbacks;
            entry.expectedOutgoingCalls[i].success = i == 1;
        }
        entry.expectedOutgoingCalls[0].rollingHash = _hCallEnd(
            _hCallBegin(_hNestedBegin(fireHash, innerHash), _incomingCallHash(callbacks[0])),
            true,
            abi.encode(uint256(1))
        );
        entry.expectedOutgoingCalls[0].returnData =
            abi.encodeWithSelector(RemoteRateGate.RateNotReady.selector, uint256(1));
        bytes memory correctAnswer = abi.encode(uint256(2));
        bytes32 checkpoint = _hCallEnd(
            _hCallBegin(_hNestedBegin(fireHash, innerHash), _incomingCallHash(callbacks[0])), true, correctAnswer
        );
        entry.expectedOutgoingCalls[1].returnData = correctAnswer;
        entry.expectedOutgoingCalls[1].rollingHash = checkpoint;
        entry.rollingHash = _hCallEnd(_hNestedEnd(checkpoint), true, "");
        L2Entry[] memory entries = new L2Entry[](1);
        entries[0] = entry;
        vm.prank(SYSTEM_ADDRESS);
        manager.executeIncomingCrossChainCall(entries, new StaticExecutionEntryL2[](0));

        assertFalse(caller.firstSucceeded());
        assertEq(caller.firstResult(), entry.expectedOutgoingCalls[0].returnData);
        assertTrue(caller.retrySucceeded());
        assertEq(caller.retryResult(), correctAnswer);
        assertEq(caller.rate(), 2);
    }

    function test_ParentRevertAllowsSuccessfulCallRetry() public {
        address remote = address(new RemoteRateEcho());
        bytes memory data = abi.encodeCall(RemoteRateEcho.run, ());
        rate = 1;
        (bool ok, bytes memory result) = address(this).call(abi.encodeCall(this.callThenRevert, (remote)));
        assertFalse(ok);
        assertEq(result, abi.encodeWithSelector(ParentRevertedAfterSuccess.selector, uint256(1)));
        assertEq(RemoteRateEcho(remote).successfulCalls(), 0);
        rate = 2;
        assertEq(RemoteRateEcho(remote).run(), 2);

        address proxy = manager.createCrossChainProxy(remote, REMOTE_ROLLUP_ID);
        bytes32 key = _ccHash(false, address(this), TEST_ROLLUP_ID, remote, REMOTE_ROLLUP_ID, 0, data);
        CrossChainCall memory callback =
            _cc(address(this), 0, abi.encodeCall(IRetryRate.rate, ()), remote, REMOTE_ROLLUP_ID);
        callback.isStatic = true;
        L2Entry[] memory entries = new L2Entry[](2);
        for (uint256 i; i < 2; i++) {
            entries[i] =
                _buildSimpleEntry(key, callback, abi.encode(i + 1), _rhSingle(key, callback, true, abi.encode(i + 1)));
        }
        _loadEntries(entries, new StaticExecutionEntryL2[](0));
        rate = 1;
        (ok, result) = address(this).call(abi.encodeCall(this.callThenRevert, (proxy)));
        assertFalse(ok);
        assertEq(result, abi.encodeWithSelector(ParentRevertedAfterSuccess.selector, uint256(1)));
        assertEq(manager.entryIndex(), 0, "parent revert undoes a successful consumption");
        rate = 2;
        (ok, result) = proxy.call(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(2)));
    }

    /// @dev Parent-rollback example on L2: two successful nested rows share one key (R100, R5). The
    ///      first payment validates R100 and then reverts; after the local write the retry rejects R100
    ///      by its checkpoint and validates R5. `reversed` lists R5 first.
    function _runNestedAnswerAfterParentRollback(bool reversed) internal {
        address proxy = manager.createCrossChainProxy(REMOTE_AMOUNT, REMOTE_ROLLUP_ID);
        NestedPaymentBatch app = new NestedPaymentBatch(proxy);
        CrossChainCall memory outer =
            _cc(address(app), 0, abi.encodeCall(NestedPaymentBatch.batch, ()), address(0xA11CE), REMOTE_ROLLUP_ID);
        bytes32 key = _incomingCallHash(outer);
        bytes32 fireHash = _hCallBegin(_hEntryBeginL2(key), key);
        bytes32 innerHash = _ccHash(
            false, address(app), TEST_ROLLUP_ID, REMOTE_AMOUNT, REMOTE_ROLLUP_ID, 0, abi.encodeCall(IRemoteAmount.f, ())
        );
        CrossChainCall[] memory callbacks = new CrossChainCall[](1);
        callbacks[0] =
            _cc(address(app), 0, abi.encodeCall(NestedPaymentBatch.getAmount, ()), REMOTE_AMOUNT, REMOTE_ROLLUP_ID);
        callbacks[0].isStatic = true;
        bytes32 callbackStart = _hCallBegin(_hNestedBegin(fireHash, innerHash), _incomingCallHash(callbacks[0]));

        L2Entry memory entry = _buildSimpleEntry(key, outer, "", bytes32(0));
        entry.expectedOutgoingCalls = new ExpectedOutgoingCrossChainCall[](2);
        uint256[2] memory answers = reversed ? [uint256(5), 100] : [uint256(100), 5];
        for (uint256 i; i < 2; i++) {
            entry.expectedOutgoingCalls[i].expectedOutgoingHash = _expectedOutgoingHash(innerHash, fireHash);
            entry.expectedOutgoingCalls[i].incomingCalls = callbacks;
            entry.expectedOutgoingCalls[i].rollingHash = _hCallEnd(callbackStart, true, abi.encode(answers[i]));
            entry.expectedOutgoingCalls[i].success = true;
            entry.expectedOutgoingCalls[i].returnData = abi.encode(answers[i]);
        }
        // Only the second payment's nested call survives: it read 5.
        entry.rollingHash = _hCallEnd(_hNestedEnd(_hCallEnd(callbackStart, true, abi.encode(uint256(5)))), true, "");
        L2Entry[] memory entries = new L2Entry[](1);
        entries[0] = entry;
        vm.prank(SYSTEM_ADDRESS);
        manager.executeIncomingCrossChainCall(entries, new StaticExecutionEntryL2[](0));

        assertEq(
            app.firstRevert(),
            abi.encodeWithSelector(NestedPaymentBatch.FailedAfterward.selector, uint256(100)),
            "first attempt receives 100"
        );
        assertEq(app.credit(), 5, "retry credits only 5");
        assertEq(app.amount(), 5);
    }

    function test_NestedAnswerAfterParentRollbackUsesCurrentState() public {
        _runNestedAnswerAfterParentRollback(false);
    }

    function test_NestedAnswerAfterParentRollbackUsesCurrentState_Reversed() public {
        _runNestedAnswerAfterParentRollback(true);
    }

    function expensiveRate() external view returns (uint256) {
        bytes32 accumulator;
        for (uint256 i; i < 2_000; i++) {
            accumulator = keccak256(abi.encode(accumulator, i));
        }
        require(accumulator != bytes32(0), "unexpected digest");
        return rate;
    }

    function test_StaticRetryCanExhaustBudgetThatFitsEitherCandidateAlone() public {
        rate = 1;
        uint256 beforeGas = gasleft();
        (bool ok, bytes memory result) = address(this).staticcall(abi.encodeCall(this.expensiveRate, ()));
        // The margin covers the callback proxy's own work and the 1/64 withheld at each of its two hops.
        uint64 callbackGas = uint64(beforeGas - gasleft() + 40_000);
        // Headroom covers the proxy + manager lookup with cold accounts and slots (an isolated run
        // starts every call cold); it stays far below one callback, so two candidates never fit.
        uint64 quoteGas = callbackGas + 150_000;
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(1)));

        address remote = address(new ExpensiveCallbackQuote());
        bytes memory data = abi.encodeCall(ExpensiveCallbackQuote.read, ());
        (ok, result) = remote.staticcall{gas: quoteGas}(data);
        assertTrue(ok, "native quote fits this budget");
        assertEq(result, abi.encode(uint256(1)));
        rate = 2;
        (ok, result) = remote.staticcall{gas: quoteGas}(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(2)));

        address proxy = manager.createCrossChainProxy(remote, REMOTE_ROLLUP_ID);
        bytes32 key = _ccHash(true, address(this), TEST_ROLLUP_ID, remote, REMOTE_ROLLUP_ID, 0, data);
        StaticExecutionEntryL2[] memory rows = new StaticExecutionEntryL2[](2);
        for (uint256 i; i < 2; i++) {
            rows[i].proxyEntryHash = key;
            rows[i].incomingCalls = new CrossChainCall[](1);
            rows[i].incomingCalls[0] =
                _cc(address(this), 0, abi.encodeCall(this.expensiveRate, ()), remote, REMOTE_ROLLUP_ID);
            rows[i].incomingCalls[0].isStatic = true;
            rows[i].incomingCalls[0].gas = callbackGas;
            rows[i].rollingHash = _hStatic(bytes32(0), true, abi.encode(i + 1));
            rows[i].success = true;
            rows[i].returnData = abi.encode(i + 1);
        }
        _loadEntries(new L2Entry[](0), rows);
        rate = 1;
        (ok, result) = proxy.staticcall{gas: quoteGas}(data);
        assertTrue(ok, "one candidate fits including EEZ overhead");
        assertEq(result, abi.encode(uint256(1)));
        rate = 2;
        (ok, result) = proxy.staticcall{gas: quoteGas}(data);
        assertFalse(ok);
        assertEq(result, abi.encodeWithSelector(EEZBase.InsufficientCallGas.selector, callbackGas));

        // Reordering does not fix the sequence: whichever candidate is second
        // cannot be reached within the caller's cap after the expensive first try.
        StaticExecutionEntryL2 memory first = rows[0];
        rows[0] = rows[1];
        rows[1] = first;
        _loadEntries(new L2Entry[](0), rows);
        (ok, result) = proxy.staticcall{gas: quoteGas}(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(2)));
        rate = 1;
        (ok, result) = proxy.staticcall{gas: quoteGas}(data);
        assertFalse(ok);
        assertEq(result, abi.encodeWithSelector(EEZBase.InsufficientCallGas.selector, callbackGas));
    }

    function test_GasSensitiveStaticResultsCannotBeDistinguishedWithoutCallbacks() public {
        GasSensitiveStaticRead target = new GasSensitiveStaticRead();
        bytes memory data = abi.encodeCall(GasSensitiveStaticRead.read, ());
        (bool ok, bytes memory result) = address(target).staticcall{gas: 200_000}(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(1)));
        (ok, result) = address(target).staticcall{gas: 600_000}(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(2)));

        // Both are legitimate read outcomes, but gas-independent lookup gives them
        // one key. With no callbacks, both candidates have the same zero sub-hash.
        address proxy = manager.createCrossChainProxy(address(target), REMOTE_ROLLUP_ID);
        bytes32 key = _ccHash(true, address(this), TEST_ROLLUP_ID, address(target), REMOTE_ROLLUP_ID, 0, data);
        StaticExecutionEntryL2[] memory rows = new StaticExecutionEntryL2[](2);
        for (uint256 i; i < 2; i++) {
            rows[i].proxyEntryHash = key;
            rows[i].incomingCalls = new CrossChainCall[](0);
            rows[i].success = true;
            rows[i].returnData = abi.encode(i + 1);
        }
        _loadEntries(new L2Entry[](0), rows);
        (ok, result) = proxy.staticcall{gas: 200_000}(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(1)));
        (ok, result) = proxy.staticcall{gas: 600_000}(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(1)), "first row wins at both gas budgets");
    }
}

contract EEZExpressivenessL1Test is Base {
    uint256 public rate;

    error ParentRevertedAfterSuccess(uint256 returnedRate);

    function callThenRevert(address proxy) external {
        uint256 returnedRate = RemoteRateEcho(proxy).run();
        revert ParentRevertedAfterSuccess(returnedRate);
    }

    function setUp() public {
        setUpBase();
    }

    function test_StaticRevertCanRetryAfterLocalWrite() public {
        RollupHandle memory r = _makeRollup(bytes32(0));
        address gate = address(new RemoteRateGate());
        address proxy = rollups.createCrossChainProxy(gate, uint64(r.id));
        bytes memory data = abi.encodeCall(RemoteRateGate.read, ());
        bytes memory expectedRevert = abi.encodeWithSelector(RemoteRateGate.RateNotReady.selector, uint256(1));
        bytes32 key = _ccHash(true, address(this), 0, gate, uint64(r.id), 0, data);
        StaticExecutionEntry[] memory rows = new StaticExecutionEntry[](2);
        for (uint256 i; i < 2; i++) {
            rows[i].proxyEntryHash = key;
            rows[i].destinationRollupId = uint64(r.id);
            rows[i].expectedRoots = new ExpectedRootPerRollup[](1);
            rows[i].expectedRoots[0] = ExpectedRootPerRollup(uint64(r.id), bytes32(0));
            rows[i].l2ToL1Calls =
                _oneCall(_staticCall(gate, uint64(r.id), address(this), abi.encodeCall(IRetryRate.rate, ())));
            rows[i].rollingHash = _hStatic(bytes32(0), true, abi.encode(i + 1));
            rows[i].success = i == 1;
            rows[i].returnData = i == 0 ? expectedRevert : abi.encode(uint256(2));
        }
        _postBatchOne(r, _emptyEntries(), rows, 0, 0);
        rate = 1;
        (bool ok, bytes memory result) = proxy.staticcall(data);
        assertFalse(ok);
        assertEq(result, expectedRevert);
        rate = 2;
        (ok, result) = proxy.staticcall(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(2)));
        assertEq(_getRollupState(r.id), bytes32(0));
    }

    function test_TopLevelRevertedCallReachesSuccessCandidateAfterLocalWrite() public {
        RollupHandle memory r = _makeRollup(bytes32(0));
        address gate = address(new RemoteRateGate());
        address proxy = rollups.createCrossChainProxy(gate, uint64(r.id));
        bytes memory data = abi.encodeCall(RemoteRateGate.run, ());
        bytes32 key = _ccHash(false, address(this), 0, gate, uint64(r.id), 0, data);
        bytes32 callbackHash =
            _ccHash(true, gate, uint64(r.id), address(this), 0, 0, abi.encodeCall(IRetryRate.rate, ()));
        ExecutionEntry[] memory entries = new ExecutionEntry[](2);
        for (uint256 i; i < 2; i++) {
            entries[i] = _shellEntry(r.id, _oneDelta(r.id, bytes32(0), i == 0 ? bytes32(0) : keccak256("committed"), 0));
            entries[i].proxyEntryHash = key;
            entries[i].l2ToL1Calls =
                _oneCall(_staticCall(gate, uint64(r.id), address(this), abi.encodeCall(IRetryRate.rate, ())));
            entries[i].rollingHash = _hCallEnd(
                _hCallBegin(_hEntryBegin(entries[i].rollupUpdates, key), callbackHash), true, abi.encode(i + 1)
            );
            entries[i].returnData = abi.encode(i + 1);
        }
        entries[0].success = false;
        entries[0].returnData = abi.encodeWithSelector(RemoteRateGate.RateNotReady.selector, uint256(1));
        _postBatchOne(r, entries, _emptyStaticEntries(), 0, 0);

        rate = 1;
        (bool ok, bytes memory result) = proxy.call(data);
        assertFalse(ok);
        assertEq(result, entries[0].returnData);
        assertEq(_getRollupState(r.id), bytes32(0));
        rate = 2;
        (ok, result) = proxy.call(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(2)));
    }

    function test_NestedRevertedCallReachesSuccessCandidateAfterLocalWrite() public {
        RollupHandle memory r = _makeRollup(bytes32(0));
        address gate = address(new RemoteRateGate());
        address proxy = rollups.createCrossChainProxy(gate, uint64(r.id));
        RetryRateCaller caller = new RetryRateCaller(proxy);
        bytes memory outerData = abi.encodeCall(RetryRateCaller.attemptTwice, ());
        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0] = _shellEntry(r.id, _oneDelta(r.id, bytes32(0), keccak256("committed"), 0));
        entries[0].l2ToL1Calls = _oneCall(_call(address(0xA11CE), uint64(r.id), address(caller), 0, outerData));
        bytes32 outerHash = _ccHash(false, address(0xA11CE), uint64(r.id), address(caller), 0, 0, outerData);
        bytes32 fireHash = _hCallBegin(_hEntryBegin(entries[0].rollupUpdates, bytes32(0)), outerHash);
        bytes32 innerHash =
            _ccHash(false, address(caller), 0, gate, uint64(r.id), 0, abi.encodeCall(RemoteRateGate.run, ()));
        bytes32 callbackHash =
            _ccHash(true, gate, uint64(r.id), address(caller), 0, 0, abi.encodeCall(IRetryRate.rate, ()));
        entries[0].rollingHash = _hCallEnd(fireHash, true, "");
        entries[0].expectedL1ToL2Calls = new ExpectedL1ToL2Call[](2);
        for (uint256 i; i < 2; i++) {
            entries[0].expectedL1ToL2Calls[i].expectedL1toL2Hash = _expectedL1toL2Hash(innerHash, fireHash);
            entries[0].expectedL1ToL2Calls[i].l2ToL1Calls =
                _oneCall(_staticCall(gate, uint64(r.id), address(caller), abi.encodeCall(IRetryRate.rate, ())));
            entries[0].expectedL1ToL2Calls[i].success = i == 1;
        }
        bytes memory expectedRevert = abi.encodeWithSelector(RemoteRateGate.RateNotReady.selector, uint256(1));
        entries[0].expectedL1ToL2Calls[0].returnData = expectedRevert;
        entries[0].expectedL1ToL2Calls[0].rollingHash =
            _hCallEnd(_hCallBegin(_hNestedBegin(fireHash, innerHash), callbackHash), true, abi.encode(uint256(1)));
        bytes memory correctAnswer = abi.encode(uint256(2));
        bytes32 checkpoint =
            _hCallEnd(_hCallBegin(_hNestedBegin(fireHash, innerHash), callbackHash), true, correctAnswer);
        entries[0].expectedL1ToL2Calls[1].returnData = correctAnswer;
        entries[0].expectedL1ToL2Calls[1].rollingHash = checkpoint;
        entries[0].rollingHash = _hCallEnd(_hNestedEnd(checkpoint), true, "");
        _postBatchOne(r, entries, _emptyStaticEntries(), 1, 0);
        assertFalse(caller.firstSucceeded());
        assertEq(caller.firstResult(), expectedRevert);
        assertTrue(caller.retrySucceeded());
        assertEq(caller.retryResult(), correctAnswer);
        assertEq(caller.rate(), 2);
    }

    /// @dev Parent-rollback example on L1: two successful nested rows share one key (R100, R5). The
    ///      first payment validates R100 and then reverts; after the local write the retry rejects R100
    ///      by its checkpoint and validates R5. `reversed` lists R5 first.
    function _runNestedAnswerAfterParentRollback(bool reversed) internal {
        RollupHandle memory r = _makeRollup(bytes32(0));
        uint64 rid = uint64(r.id);
        address proxy = rollups.createCrossChainProxy(REMOTE_AMOUNT, rid);
        NestedPaymentBatch app = new NestedPaymentBatch(proxy);
        bytes memory outerData = abi.encodeCall(NestedPaymentBatch.batch, ());
        bytes memory getAmount = abi.encodeCall(NestedPaymentBatch.getAmount, ());

        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0] = _shellEntry(r.id, _oneDelta(r.id, bytes32(0), keccak256("committed"), 0));
        entries[0].l2ToL1Calls = _oneCall(_call(address(0xA11CE), rid, address(app), 0, outerData));
        bytes32 fireHash = _hCallBegin(
            _hEntryBegin(entries[0].rollupUpdates, bytes32(0)),
            _ccHash(false, address(0xA11CE), rid, address(app), 0, 0, outerData)
        );
        bytes32 innerHash = _ccHash(false, address(app), 0, REMOTE_AMOUNT, rid, 0, abi.encodeCall(IRemoteAmount.f, ()));
        bytes32 callbackStart = _hCallBegin(
            _hNestedBegin(fireHash, innerHash), _ccHash(true, REMOTE_AMOUNT, rid, address(app), 0, 0, getAmount)
        );

        entries[0].expectedL1ToL2Calls = new ExpectedL1ToL2Call[](2);
        uint256[2] memory answers = reversed ? [uint256(5), 100] : [uint256(100), 5];
        for (uint256 i; i < 2; i++) {
            ExpectedL1ToL2Call memory row = entries[0].expectedL1ToL2Calls[i];
            row.expectedL1toL2Hash = _expectedL1toL2Hash(innerHash, fireHash);
            row.l2ToL1Calls = _oneCall(_staticCall(REMOTE_AMOUNT, rid, address(app), getAmount));
            row.rollingHash = _hCallEnd(callbackStart, true, abi.encode(answers[i]));
            row.success = true;
            row.returnData = abi.encode(answers[i]);
        }
        // Only the second payment's nested call survives: it read 5.
        entries[0].rollingHash =
            _hCallEnd(_hNestedEnd(_hCallEnd(callbackStart, true, abi.encode(uint256(5)))), true, "");
        _postBatchOne(r, entries, _emptyStaticEntries(), 1, 0);

        assertEq(
            app.firstRevert(),
            abi.encodeWithSelector(NestedPaymentBatch.FailedAfterward.selector, uint256(100)),
            "first attempt receives 100"
        );
        assertEq(app.credit(), 5, "retry credits only 5");
        assertEq(_getRollupState(r.id), keccak256("committed"), "entry commits");
    }

    function test_NestedAnswerAfterParentRollbackUsesCurrentState() public {
        _runNestedAnswerAfterParentRollback(false);
    }

    function test_NestedAnswerAfterParentRollbackUsesCurrentState_Reversed() public {
        _runNestedAnswerAfterParentRollback(true);
    }

    /// @dev Immediate L2Tx entry calling `app.relay()`, with one nested row on the `f()` key whose
    ///      checkpoint covers the callback reading 5 and whose saved answer is `savedAnswer`. The
    ///      entry's hash is the honest one: the app returns 5.
    function _relayEntry(
        RollupHandle memory r,
        NestedPaymentBatch app,
        uint256 savedAnswer
    )
        internal
        view
        returns (ExecutionEntry[] memory entries)
    {
        uint64 rid = uint64(r.id);
        bytes memory outerData = abi.encodeCall(NestedPaymentBatch.relay, ());
        bytes memory getAmount = abi.encodeCall(NestedPaymentBatch.getAmount, ());
        entries = new ExecutionEntry[](1);
        entries[0] = _shellEntry(r.id, _oneDelta(r.id, bytes32(0), keccak256("committed"), 0));
        entries[0].l2ToL1Calls = _oneCall(_call(address(0xA11CE), rid, address(app), 0, outerData));
        bytes32 fireHash = _hCallBegin(
            _hEntryBegin(entries[0].rollupUpdates, bytes32(0)),
            _ccHash(false, address(0xA11CE), rid, address(app), 0, 0, outerData)
        );
        bytes32 innerHash = _ccHash(false, address(app), 0, REMOTE_AMOUNT, rid, 0, abi.encodeCall(IRemoteAmount.f, ()));
        bytes32 checkpoint = _hCallEnd(
            _hCallBegin(
                _hNestedBegin(fireHash, innerHash), _ccHash(true, REMOTE_AMOUNT, rid, address(app), 0, 0, getAmount)
            ),
            true,
            abi.encode(uint256(5))
        );
        entries[0].expectedL1ToL2Calls = new ExpectedL1ToL2Call[](1);
        entries[0].expectedL1ToL2Calls[0] = ExpectedL1ToL2Call({
            expectedL1toL2Hash: _expectedL1toL2Hash(innerHash, fireHash),
            l2ToL1Calls: _oneCall(_staticCall(REMOTE_AMOUNT, rid, address(app), getAmount)),
            rollingHash: checkpoint,
            success: true,
            returnData: abi.encode(savedAnswer)
        });
        entries[0].rollingHash = _hCallEnd(_hNestedEnd(checkpoint), true, abi.encode(uint256(5)));
    }

    /// @notice A row with the right checkpoint but a wrong saved answer validates (the answer is not
    ///         folded). When the app returns that answer, the outer `CALL_END` exposes it and the
    ///         entry fails its hash check.
    function test_WrongSavedAnswerFailsOuterHashWhenReturned() public {
        _postAppEntry(true, 100, true);
    }

    /// @notice Control: with the right saved answer the same entry commits.
    function test_RightSavedAnswerCommitsWhenReturned() public {
        assertEq(_getRollupState(_postAppEntry(true, 5, false)), keccak256("committed"));
    }

    /// @notice A nested miss inside a frame that then reverts is erased with that frame: the
    ///         entry's hash has no `CALL_NOT_FOUND`, and the entry commits.
    function test_NestedMissErasedByEnclosingRevert() public {
        assertEq(_getRollupState(_postAppEntry(false, 0, false)), keccak256("committed"));
    }

    /// @dev Posts a new rollup's immediate entry calling a new app: `_relayEntry(savedAnswer)` when
    ///      `relay`, otherwise `_probeEntry`. `rejected` expects the post to revert. Returns the rollup id.
    function _postAppEntry(bool relay, uint256 savedAnswer, bool rejected) internal returns (uint256 rollupId) {
        RollupHandle memory r = _makeRollup(bytes32(0));
        NestedPaymentBatch app = new NestedPaymentBatch(rollups.createCrossChainProxy(REMOTE_AMOUNT, uint64(r.id)));
        ExecutionEntry[] memory entries = relay ? _relayEntry(r, app, savedAnswer) : _probeEntry(r, app);
        if (rejected) vm.expectRevert(EEZ.AllImmediateL2TxsFailed.selector);
        _postBatchOne(r, entries, _emptyStaticEntries(), 1, 0);
        return r.id;
    }

    /// @dev Immediate L2Tx entry calling `app.tryProbe()` with no nested rows; its hash has no miss marker.
    function _probeEntry(
        RollupHandle memory r,
        NestedPaymentBatch app
    )
        internal
        pure
        returns (ExecutionEntry[] memory entries)
    {
        uint64 rid = uint64(r.id);
        bytes memory outerData = abi.encodeCall(NestedPaymentBatch.tryProbe, ());
        entries = new ExecutionEntry[](1);
        entries[0] = _shellEntry(r.id, _oneDelta(r.id, bytes32(0), keccak256("committed"), 0));
        entries[0].l2ToL1Calls = _oneCall(_call(address(0xA11CE), rid, address(app), 0, outerData));
        bytes32 fireHash = _hCallBegin(
            _hEntryBegin(entries[0].rollupUpdates, bytes32(0)),
            _ccHash(false, address(0xA11CE), rid, address(app), 0, 0, outerData)
        );
        entries[0].rollingHash = _hCallEnd(fireHash, true, "");
    }

    function test_ParentRevertAllowsSuccessfulCallRetry() public {
        RollupHandle memory r = _makeRollup(bytes32(0));
        address remote = address(new RemoteRateEcho());
        address proxy = rollups.createCrossChainProxy(remote, uint64(r.id));
        bytes memory data = abi.encodeCall(RemoteRateEcho.run, ());
        bytes32 key = _ccHash(false, address(this), 0, remote, uint64(r.id), 0, data);
        bytes32 callbackHash =
            _ccHash(true, remote, uint64(r.id), address(this), 0, 0, abi.encodeCall(IRetryRate.rate, ()));
        ExecutionEntry[] memory entries = new ExecutionEntry[](2);
        for (uint256 i; i < 2; i++) {
            entries[i] = _shellEntry(r.id, _oneDelta(r.id, bytes32(0), keccak256(abi.encode(i)), 0));
            entries[i].proxyEntryHash = key;
            entries[i].l2ToL1Calls =
                _oneCall(_staticCall(remote, uint64(r.id), address(this), abi.encodeCall(IRetryRate.rate, ())));
            entries[i].rollingHash = _hCallEnd(
                _hCallBegin(_hEntryBegin(entries[i].rollupUpdates, key), callbackHash), true, abi.encode(i + 1)
            );
            entries[i].returnData = abi.encode(i + 1);
        }
        _postBatchOne(r, entries, _emptyStaticEntries(), 0, 0);
        rate = 1;
        (bool ok, bytes memory result) = address(this).call(abi.encodeCall(this.callThenRevert, (proxy)));
        assertFalse(ok);
        assertEq(result, abi.encodeWithSelector(ParentRevertedAfterSuccess.selector, uint256(1)));
        assertEq(_getRollupState(r.id), bytes32(0), "parent revert restores the original root");
        rate = 2;
        (ok, result) = proxy.call(data);
        assertTrue(ok);
        assertEq(result, abi.encode(uint256(2)));
    }
}
