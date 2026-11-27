// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

// ─────────────────────────────────────────────────────────────────────────────
//  ScriptedActor — a programmable contract standing in for the application
//  contracts a blob scenario references. The harness derives each actor's
//  behavior from the call tree: when invoked (through a source proxy by the
//  manager, or via `drive()` as a transaction's origin driver), the actor runs
//  the next queued program for its calldata — a list of proxy calls mirroring
//  the node's children — and finally returns (or reverts with) the node's
//  return data, raw.
//
//  Programs are queued PER CALLDATA HASH. An invocation tries the queued
//  programs from the queue cursor in order, each in a self-call, and runs the
//  first whose steps all match. A rolled-back invocation rolls the cursor back
//  with it, so a later identical call can select a different program.
//
//  Static reads can't touch the queue (view context), so they resolve from a
//  result map keyed by (actor position, calldata). The position is the program
//  and step the actor is running (zero when idle), so a read can answer
//  differently between steps of the running program. STATICCALL context is
//  detected with the same transient-store probe `CrossChainProxy` uses.
// ─────────────────────────────────────────────────────────────────────────────

import {
    STEP_CALL,
    STEP_CALL_EXPECT_REVERT,
    STEP_STATIC_READ,
    STEP_SUBCONTEXT_REVERT,
    STEP_STATIC_EXPECT_REVERT
} from "./BlobConstants.sol";

contract ScriptedActor {
    /// @dev Sentinel a forced-revert sub-context terminates with.
    error ForcedRevert();

    /// @dev The most common authoring error: an invocation found no (further) program
    ///      for its calldata — usually a repeated identical call draining the queue.
    error NoProgramQueued(address actor, bytes invokeData, uint256 queued, uint256 consumed);
    /// @dev A step's proxy call had the wrong success/revert outcome. `result` is the
    ///      raw return/revert payload observed.
    error StepOutcomeMismatch(uint256 stepIndex, address target, bool expectedSuccess, bytes result);
    /// @dev A step's return/revert payload differed from the scripted expectation.
    error StepDataMismatch(uint256 stepIndex, address target, bytes expected, bytes got);
    /// @dev A Snapshot span self-call ended without the ForcedRevert sentinel AND
    ///      without an inner failure to bubble (it returned successfully).
    error SpanDidNotRevert();
    error UnknownStaticRead(address actor, bytes32 position, bytes data);

    struct Step {
        uint8 kind;
        address target; // the cross-chain proxy (on this actor's chain) to call
        uint256 value;
        uint64 stepGas; // explicit gas for mutable proxy calls (reproduces the probed callGas); 0 = forward all
        bytes data;
        bytes expected; // exact return / revert payload
        uint16 subCount; // STEP_SUBCONTEXT_REVERT: how many following steps the region covers
    }

    struct Program {
        bool finalRevert;
        bytes finalData;
    }

    Program[] internal _programs;
    mapping(uint256 => Step[]) internal _steps;
    mapping(bytes32 => uint256[]) internal _queue; // calldata hash → program ids, FIFO
    mapping(bytes32 => uint256) internal _queueCursor;

    mapping(bytes32 => bool) internal _staticKnown; // (position, calldata) key → static read result
    mapping(bytes32 => bool) internal _staticReverts;
    mapping(bytes32 => bytes) internal _staticReturns;
    mapping(bytes32 => Step[]) internal _staticSteps; // sub-reads performed before answering

    /// @notice Committed mutable executions — a rolled-back invocation (span marker,
    ///         failed entry, forced-revert region) rolls this back with it.
    uint256 public execCount;

    uint256 transient _staticDetector;
    bytes32 transient _position; // positionKey of the running program step; zero when idle

    // ──────────────────────────────────────────────
    //  Programming (harness)
    // ──────────────────────────────────────────────

    /// @notice Queues a program for invocations carrying `invokeData` (empty for `drive()`).
    /// @return id The program id, used to build `positionKey`s for its steps.
    function addProgram(
        bytes calldata invokeData,
        Step[] calldata steps,
        bool finalRevert,
        bytes calldata finalData
    )
        external
        returns (uint256 id)
    {
        id = _programs.length;
        _programs.push(Program({finalRevert: finalRevert, finalData: finalData}));
        for (uint256 i = 0; i < steps.length; i++) {
            _steps[id].push(steps[i]);
        }
        _queue[keccak256(invokeData)].push(id);
    }

    /// @notice The position an actor is at while running step `stepIndex` of program `programId`.
    function positionKey(uint256 programId, uint256 stepIndex) public pure returns (bytes32) {
        return keccak256(abi.encode(programId, stepIndex));
    }

    /// @notice Sets the answer to a static read of `data` while the actor is at `position`.
    function setStaticResult(bytes32 position, bytes calldata data, bool success, bytes calldata ret) external {
        bytes32 k = _staticKey(position, data);
        _staticKnown[k] = true;
        _staticReverts[k] = !success;
        _staticReturns[k] = ret;
    }

    /// @notice Like `setStaticResult`, but the actor first performs `steps` (static
    ///         proxy reads only — the invocation context is a STATICCALL) and asserts
    ///         each result before answering.
    function setStaticProgram(
        bytes32 position,
        bytes calldata data,
        Step[] calldata steps,
        bool success,
        bytes calldata ret
    )
        external
    {
        bytes32 k = _staticKey(position, data);
        _staticKnown[k] = true;
        _staticReverts[k] = !success;
        _staticReturns[k] = ret;
        for (uint256 i = 0; i < steps.length; i++) {
            require(
                steps[i].kind == STEP_STATIC_READ || steps[i].kind == STEP_STATIC_EXPECT_REVERT,
                "ScriptedActor: static programs allow only static reads"
            );
            _staticSteps[k].push(steps[i]);
        }
    }

    // ──────────────────────────────────────────────
    //  Invocation
    // ──────────────────────────────────────────────

    /// @notice Origin-driver entry point: runs the next program queued for the
    ///         `drive()` calldata — the transaction's root calls.
    function drive() external payable {
        _run(msg.data);
    }

    fallback() external payable {
        // STATICCALL detection: a tstore attempt in a self-call reverts in static
        // context (same probe CrossChainProxy uses, same gas cap — the static-context
        // fault consumes everything forwarded).
        (bool mutableCtx,) = address(this).call{gas: 1000}(abi.encodeCall(this.staticProbe, ()));
        if (mutableCtx) {
            _run(msg.data);
        } else {
            _serveStatic();
        }
    }

    function staticProbe() external {
        require(msg.sender == address(this), "ScriptedActor: probe is internal");
        _staticDetector = 1;
    }

    /// @notice Self-call target for STEP_SUBCONTEXT_REVERT: runs the span's steps,
    ///         then always reverts so their state effects roll back.
    function runSpanAndRevert(uint256 programId, uint256 from, uint256 count) external {
        require(msg.sender == address(this), "ScriptedActor: span is internal");
        _runSteps(programId, from, from + count);
        revert ForcedRevert();
    }

    /// @notice Self-call target for one program attempt: runs all its steps and
    ///         reverts with the first mismatch, undoing the attempt.
    function runProgramSteps(uint256 programId) external {
        require(msg.sender == address(this), "ScriptedActor: attempt is internal");
        execCount++;
        _runSteps(programId, 0, _steps[programId].length);
    }

    // ──────────────────────────────────────────────
    //  Internals
    // ──────────────────────────────────────────────

    function _run(bytes memory invokeData) internal {
        bytes32 k = keccak256(invokeData);
        uint256[] storage q = _queue[k];
        uint256 cursor = _queueCursor[k];
        if (cursor >= q.length) {
            revert NoProgramQueued(address(this), invokeData, q.length, cursor);
        }
        bytes32 callerPosition = _position;
        uint256 id;
        bool found;
        bytes memory failure;
        for (uint256 j = cursor; j < q.length; j++) {
            (found, failure) = address(this).call(abi.encodeCall(this.runProgramSteps, (q[j])));
            if (found) {
                id = q[j];
                _queueCursor[k] = j + 1;
                break;
            }
        }
        if (!found) {
            // Every queued program mismatched: surface the last mismatch.
            assembly {
                revert(add(failure, 0x20), mload(failure))
            }
        }
        _position = callerPosition;

        Program storage p = _programs[id];
        bytes memory d = p.finalData;
        if (p.finalRevert) {
            assembly {
                revert(add(d, 0x20), mload(d))
            }
        }
        assembly {
            return(add(d, 0x20), mload(d))
        }
    }

    function _runSteps(uint256 programId, uint256 start, uint256 end) internal {
        uint256 i = start;
        while (i < end) {
            Step storage s = _steps[programId][i];
            _position = positionKey(programId, i);
            if (s.kind == STEP_SUBCONTEXT_REVERT) {
                (bool ok, bytes memory ret) =
                    address(this).call(abi.encodeCall(this.runSpanAndRevert, (programId, i + 1, s.subCount)));
                if (ok) revert SpanDidNotRevert();
                if (bytes4(ret) != ForcedRevert.selector) {
                    // A step INSIDE the span failed — bubble its revert so the real
                    // mismatch surfaces instead of a generic span error.
                    assembly {
                        revert(add(ret, 0x20), mload(ret))
                    }
                }
                i += 1 + s.subCount;
            } else {
                _runStep(s, i);
                i++;
            }
        }
    }

    function _runStep(Step storage s, uint256 stepIndex) internal {
        bool ok;
        bytes memory ret;
        bool expectSuccess = s.kind == STEP_CALL || s.kind == STEP_STATIC_READ;
        if (s.kind == STEP_CALL || s.kind == STEP_CALL_EXPECT_REVERT) {
            (ok, ret) = _dispatch(s);
        } else if (s.kind == STEP_STATIC_READ || s.kind == STEP_STATIC_EXPECT_REVERT) {
            (ok, ret) = _dispatchStatic(s);
        } else {
            revert("ScriptedActor: unknown step kind");
        }
        if (ok != expectSuccess) revert StepOutcomeMismatch(stepIndex, s.target, expectSuccess, ret);
        if (keccak256(ret) != keccak256(s.expected)) revert StepDataMismatch(stepIndex, s.target, s.expected, ret);
    }

    /// @dev Mutable proxy call with the step's explicit gas when set.
    function _dispatch(Step storage s) internal returns (bool ok, bytes memory ret) {
        // Use available gas when no cap is set.
        uint256 callGas = s.stepGas == 0 ? gasleft() : s.stepGas;
        return s.target.call{value: s.value, gas: callGas}(s.data);
    }

    /// @dev Static proxy read with the step's explicit gas when set. Capping matters: the proxy's
    ///      static-context probe (`staticCheck`) burns everything forwarded to it inside a
    ///      STATICCALL, so an uncapped read would torch ~63/64 of this frame's remaining gas and
    ///      starve the explicit requests of the steps after it.
    function _dispatchStatic(Step storage s) internal view returns (bool ok, bytes memory ret) {
        // Use available gas when no cap is set.
        uint256 callGas = s.stepGas == 0 ? gasleft() : s.stepGas;
        return s.target.staticcall{gas: callGas}(s.data);
    }

    function _staticKey(bytes32 position, bytes memory data) internal pure returns (bytes32) {
        return keccak256(abi.encode(position, data));
    }

    function _serveStatic() internal view {
        bytes32 k = _staticKey(_position, msg.data);
        if (!_staticKnown[k]) revert UnknownStaticRead(address(this), _position, msg.data);
        Step[] storage steps = _staticSteps[k];
        for (uint256 i = 0; i < steps.length; i++) {
            Step storage s = steps[i];
            (bool ok, bytes memory got) = _dispatchStatic(s);
            if (ok != (s.kind == STEP_STATIC_READ)) revert StepOutcomeMismatch(i, s.target, !ok, got);
            if (keccak256(got) != keccak256(s.expected)) revert StepDataMismatch(i, s.target, s.expected, got);
        }
        bytes memory ret = _staticReturns[k];
        if (_staticReverts[k]) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        assembly {
            return(add(ret, 0x20), mload(ret))
        }
    }
}
