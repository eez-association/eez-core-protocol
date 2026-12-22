// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ICrossChainProxy} from "../interfaces/ICrossChainProxy.sol";
import {
    CrossChainCall,
    ExpectedOutgoingCrossChainCall,
    ExecutionEntry,
    StaticExecutionEntryL2
} from "../interfaces/IEEZL2.sol";
import {ProxyInfo} from "../interfaces/IEEZ.sol";
import {EEZBase} from "../base/EEZBase.sol";

/// @title EEZL2
/// @notice L2-side contract for cross-chain execution via pre-computed execution tables
/// @dev No rollups, no rollup updates, no ZK proofs. The system address loads one execution table
///      per user transaction, right before it; that transaction consumes the table's entries in
///      order via proxy calls (`executeCrossChainCall`). An inbound delivery
///      (`executeIncomingCrossChainCall`) is its own transaction and carries its own table.
/// @dev SELF-RELATIVE directional vocabulary, mirroring L1's directional style: `incomingCalls`
///      holds the cross-chain calls executed ON this L2 on behalf of remote callers (the
///      counterparty may be L1 OR another L2), and `expectedOutgoingCalls` holds the pre-computed
///      results of reentrant calls fired FROM this L2 during execution. See `IEEZL2.sol`.
/// @dev Mirrors `EEZ` (L1) structurally minus the L1-only machinery — no rollup updates / ether
///      accounting, no rollup registry, no proofs, no per-rollup queues, no proxy-protection set.
///      Each frame carries its OWN flat call array (`_processIncomingCalls` walks it by a local index, no
///      global cursor); the reentrant (outgoing) table is a single unified `expectedOutgoingCalls`,
///      content-addressed by `expectedOutgoingHash` and forward-scanned by `_lastOutgoingCallConsumed`.
contract EEZL2 is EEZBase {
    // ──────────────────────────────────────────────
    //  Immutables
    // ──────────────────────────────────────────────

    /// @notice The rollup ID this L2 belongs to
    uint64 public immutable ROLLUP_ID;

    /// @notice The system address authorized for admin operations (load/replace execution table).
    /// @dev TRUST ASSUMPTION: node-controlled system address with no private key — never adversarial
    ///      and not reentry-reachable, so table loads/replacements are trusted (no attacker can wipe
    ///      or swap the table mid-execution).
    address public immutable SYSTEM_ADDRESS;

    /// @notice Recipient of ether swept from proxies at construction, independent of system funding.
    address public immutable RECOVERY_ADDRESS;

    /// @notice Whether the `callGas` folded into outgoing call hashes is the observed `gasleft()`.
    /// @dev When false, `callGas` is fixed at 0 — outgoing hashes are then gas-independent and can
    ///      be pre-computed without observing the forwarded gas. Gas-observed keying (`true`) is the
    ///      intended production mode once the node supplies observed gas.
    bool public immutable USE_GAS_LEFT;

    // ──────────────────────────────────────────────
    //  Storage
    // ──────────────────────────────────────────────

    /// @notice Reusable execution slots; only indices below entriesLength belong to the current table.
    /// @dev Getters can expose retained inactive rows. Consumers must respect the active length.
    mapping(uint256 => ExecutionEntry) public entries;

    /// @notice Reusable static slots; only indices below staticEntriesLength are active in the load block.
    mapping(uint256 => StaticExecutionEntryL2) public staticEntries;

    /// @notice Last block number when execution table was loaded
    uint256 public lastLoadBlock;

    /// @notice Index of the next execution entry to consume
    uint256 public entryIndex;

    /// @notice Number of active execution entries, including already-consumed rows.
    uint256 public entriesLength;

    /// @notice Number of active top-level static entries.
    uint256 public staticEntriesLength;

    // ──────────────────────────────────────────────
    //  Transient execution state
    // ──────────────────────────────────────────────

    /// @notice True while inside a cross-chain call execution. Set at `_executeEntry` start, cleared
    ///         at its end; a revert rolls it back. Backs `_insideExecution()` (L1 derives the same
    ///         predicate from its proxy-protection array, which L2 doesn't have).
    bool transient _executing;

    /// @notice Forward-scan position into the entry's unified `expectedOutgoingCalls`. MUST be
    ///         transient — `_consumeNestedCall` / `staticCrossChainCall` read it from fresh reentrant
    ///         frames; it rides the `ContextResult` payload across a revert-span boundary.
    uint256 transient _lastOutgoingCallConsumed;

    // ──────────────────────────────────────────────
    //  Events
    // ──────────────────────────────────────────────

    /// @notice Emitted with the loaded execution and static entries after replacing both tables
    ///         and resetting entryIndex to zero.
    event ExecutionTableLoaded(ExecutionEntry[] entries, StaticExecutionEntryL2[] staticEntries);

    /// @notice Emitted when an execution entry is consumed
    event ExecutionConsumed(bytes32 indexed crossChainCallHash, uint256 indexed entryIndex);

    /// @notice Emitted when the system address initiates an incoming cross-chain call from another
    ///         rollup. Field order mirrors `computeCrossChainCallHash`; all fields are the inbound
    ///         call's own (`incomingCalls[0]`), folded into its hash.
    event IncomingCrossChainCallExecuted(
        bytes32 indexed crossChainCallHash,
        bool isStatic,
        address sourceAddress,
        uint64 sourceRollup,
        address destination,
        uint256 value,
        uint64 callGas,
        bytes data
    );

    /// @notice Emitted when a cross-chain call LEAVING this L2 is executed via proxy. `callGas` is
    ///         the value folded into the hash: with `USE_GAS_LEFT`, the gas left when the hash is
    ///         computed (after proxy validation, the block check and any system-address transfer); else 0.
    /// @dev Overloads `EEZBase.CrossChainCallExecuted` (L1's five-field form) with an extra
    ///      trailing `callGas`; the two signatures have different topic0s.
    event CrossChainCallExecuted(
        bytes32 indexed crossChainCallHash,
        address indexed proxy,
        address sourceAddress,
        bytes callData,
        uint256 value,
        uint64 callGas
    );

    /// @notice Emitted after each call completes in `_processIncomingCalls`.
    /// @dev Logs inside a revertNextNCalls span are discarded, since that context will be reverted.
    ///      Call numbers are local to each frame's array and restart in nested frames.
    event CallResult(uint256 indexed entryIndex, uint256 indexed callNumber, bool success, bytes returnData);

    /// @notice Emitted after entry checks
    event EntryExecuted(
        uint256 indexed entryIndex, bytes32 rollingHash, uint256 callsProcessed, uint256 outgoingCallsConsumed
    );

    /// @notice Emitted after `executeInContextAndRevert` rolls back a `revertNextNCalls` span.
    /// @dev `startCallNumber` is the position of the span's first call in its call array; `nCalls`
    ///      is the number of calls in the span.
    event CallsReverted(uint256 indexed entryIndex, uint256 startCallNumber, uint256 nCalls);

    // ──────────────────────────────────────────────
    //  Errors
    // ──────────────────────────────────────────────

    /// @notice Error when caller is not the system address
    error Unauthorized();

    /// @notice Error when constructor is given the reserved mainnet rollup id (0)
    error InvalidRollupId();

    /// @notice The proxy recovery recipient must be nonzero, as on L1.
    error InvalidRecoveryAddress();

    /// @notice Error when execution is attempted in a different block than the last load
    error ExecutionNotInCurrentBlock();

    /// @notice Error when ETH transfer to system address fails
    error EtherTransferFailed();

    /// @notice Error when `executeIncomingCrossChainCall` is called with no entries
    error EmptyEntries();

    /// @notice Entry 0 has no incoming calls — `incomingCalls[0]` must be the inbound call
    error EmptyIncomingCalls();

    /// @notice Entry 0's `proxyEntryHash` doesn't match the hash of its own `incomingCalls[0]`
    error EntryHashMismatch();

    /// @notice No entry matched an outgoing call: a top-level mutable miss, or a static miss in
    ///         either branch. Carries the computed L2-outgoing hash and the observed `callGas` so
    ///         the entry-builder can reproduce the key.
    /// @dev Observability aid: unlike L1's bare `ExecutionNotFound`, the payload exposes the key
    ///      the manager searched for, which under `USE_GAS_LEFT` is difficult to be computed off-chain.
    error EntryNotFound(bytes32 crossChainCallHash, uint64 callGas);

    /// @notice A `revertNextNCalls` span declares more calls than remain in its array (malformed entry).
    error RevertSpanOutOfBounds(uint256 start, uint256 span, uint256 length);

    // ──────────────────────────────────────────────
    //  Constructor
    // ──────────────────────────────────────────────

    /// @notice Configures this L2's identity, privileged system caller, and outgoing call gas hashing.
    /// @param _rollupId Non-zero; 0 is reserved as the mainnet sentinel in call hashes.
    /// @param _systemAddress The privileged address allowed to load execution tables
    /// @param _useGasLeft Whether outgoing call hashes fold the observed `gasleft()` (true) or a
    ///        fixed 0 (false — gas-independent keying)
    /// @param _recoveryAddress Nonzero recipient of ether swept from proxies at construction
    /// @param _crossChainProxyImplementation Deployed `CrossChainProxy` contract
    constructor(
        uint64 _rollupId,
        address _systemAddress,
        bool _useGasLeft,
        address _recoveryAddress,
        address _crossChainProxyImplementation
    )
        EEZBase(_crossChainProxyImplementation)
    {
        if (_rollupId == 0) revert InvalidRollupId();
        if (_recoveryAddress == address(0)) revert InvalidRecoveryAddress();
        RECOVERY_ADDRESS = _recoveryAddress;
        ROLLUP_ID = _rollupId;
        SYSTEM_ADDRESS = _systemAddress;
        USE_GAS_LEFT = _useGasLeft;
    }

    // ──────────────────────────────────────────────
    //  Modifiers
    // ──────────────────────────────────────────────

    /// @dev Restricts execution to the configured SYSTEM_ADDRESS; other callers revert Unauthorized.
    modifier onlySystemAddress() {
        if (msg.sender != SYSTEM_ADDRESS) revert Unauthorized();
        _;
    }

    // ──────────────────────────────────────────────
    //  Admin: load execution table
    // ──────────────────────────────────────────────

    /// @notice Loads execution entries and static entries into the execution table (system only)
    /// @dev Replaces active bounds and overwrites slots without deleting the old table.
    ///      Retained inactive slots are never searched. Entries must be consumed in the same block.
    ///      Payable: msg.value adds pooled system funding. Table replacement retains unused ETH;
    ///      no per-table ledger or per-load conservation check exists. The node/circuit must
    ///      reconcile inventory across partial consumption, replacement and reverted transfers.
    /// @dev Intended use: one table per user transaction, loaded right before it. The contract does
    ///      not prevent sharing a table across transactions in a block, but that opens edge cases
    ///      (e.g. stale entries consumed by a later transaction).
    /// @param _entries The execution entries to load
    /// @param _staticEntries The top-level static entries to load
    function loadExecutionTable(
        ExecutionEntry[] calldata _entries,
        StaticExecutionEntryL2[] calldata _staticEntries
    )
        external
        payable
        onlySystemAddress
    {
        _loadExecutionTable(_entries, _staticEntries);
    }

    /// @notice Internal: replaces the execution table and resets the consumption cursor
    /// @dev Shared between `loadExecutionTable` and `executeIncomingCrossChainCall`.
    ///      Reset cost is independent of the old table size. Overwriting a row may still clear
    ///      shortened nested arrays/bytes. A reverting delivery restores rows, bounds and cursor.
    /// @param _entries Replacement execution entries in consumption order.
    /// @param _staticEntries Replacement pool of static entries pinned to execution cursors.
    function _loadExecutionTable(
        ExecutionEntry[] calldata _entries,
        StaticExecutionEntryL2[] calldata _staticEntries
    )
        internal
    {
        entryIndex = 0;
        entriesLength = _entries.length;
        staticEntriesLength = _staticEntries.length;

        for (uint256 i = 0; i < _entries.length; i++) {
            entries[i] = _entries[i];
        }
        for (uint256 i = 0; i < _staticEntries.length; i++) {
            staticEntries[i] = _staticEntries[i];
        }
        lastLoadBlock = block.number;
        emit ExecutionTableLoaded(_entries, _staticEntries);
    }

    // ──────────────────────────────────────────────
    //  Execution entry points
    // ──────────────────────────────────────────────

    /// @notice Executes a cross-chain call initiated by an authorized proxy
    /// @param sourceAddress The original caller address (msg.sender as seen by the proxy)
    /// @param callData The original calldata sent to the proxy
    /// @return result The return data from the execution
    function executeCrossChainCall(
        address sourceAddress,
        bytes calldata callData
    )
        external
        payable
        returns (bytes memory result)
    {
        (address destAddress, uint64 destRid) = _validateProxyAndGetDestinationInfo();

        // burn ether — return to system address
        if (msg.value > 0) {
            (bool success,) = SYSTEM_ADDRESS.call{value: msg.value}("");
            if (!success) revert EtherTransferFailed();
        }

        // Intentionally sample remaining gas here, after proxy/storage checks and any value
        // transfer. This is not gas at proxy or manager entry; replay must reproduce this point.
        uint64 callGas = USE_GAS_LEFT ? uint64(gasleft()) : 0;
        bytes32 crossChainCallHash = computeCrossChainCallHash(
            NOT_STATIC_CALL, sourceAddress, ROLLUP_ID, destAddress, destRid, msg.value, callGas, callData
        );
        emit CrossChainCallExecuted(crossChainCallHash, msg.sender, sourceAddress, callData, msg.value, callGas);

        if (_insideExecution()) {
            // Reentrant — resolve against the active entry's unified outgoing table
            return _consumeNestedCall(crossChainCallHash);
        }

        return _consumeAndExecute(crossChainCallHash, callGas);
    }

    /// @notice System-initiated execution of an incoming cross-chain call from another rollup
    /// @dev Atomically replaces the execution table and drives `entries[0]`; reentrant calls
    ///      consume from its `expectedOutgoingCalls`. `incomingCalls[0]` IS the inbound call —
    ///      its hash must equal `entries[0].proxyEntryHash` (checked on-chain); that it matches
    ///      what actually arrived is a prover constraint. msg.value adds pooled system funding;
    ///      node/circuit accounting must reconcile partial consumption and retained inventory
    ///      across loads (no per-table balance check). `entries[0]` stays fully general:
    ///      `success == false` reverts the whole delivery, and `revertNextNCalls` on the inbound
    ///      call rolls back its destination effects while the delivery commits.
    /// @dev Intended use: one delivery per transaction, with `_entries` holding only the inbound call's
    ///      entry; no separate `loadExecutionTable` is needed. Extra entries stay loaded for later
    ///      transactions in the block, with the same shared-table risks as `loadExecutionTable`.
    /// @param _entries The execution entries to load (entries[0] is consumed by this call)
    /// @param _staticEntries The static entries to load (used for STATICCALL reads)
    /// @return result The pre-computed return data from `entries[0]`
    function executeIncomingCrossChainCall(
        ExecutionEntry[] calldata _entries,
        StaticExecutionEntryL2[] calldata _staticEntries
    )
        external
        payable
        onlySystemAddress
        returns (bytes memory result)
    {
        if (_entries.length == 0) revert EmptyEntries();
        if (_entries[0].incomingCalls.length == 0) revert EmptyIncomingCalls();

        // 1. Replace the execution table (same logic as loadExecutionTable)
        _loadExecutionTable(_entries, _staticEntries);

        // 2. Bind the entry's identity to its own inbound call: `proxyEntryHash` must be the
        //    hash of `incomingCalls[0]` (mirrors L1 `_consumeAndExecuteEntry`'s hash match).
        CrossChainCall calldata inbound = _entries[0].incomingCalls[0];
        bytes32 crossChainCallHash = computeCrossChainCallHash(
            inbound.isStatic,
            inbound.sourceAddress,
            inbound.sourceRollupId,
            inbound.targetAddress,
            ROLLUP_ID,
            inbound.value,
            inbound.gas,
            inbound.data
        );
        ExecutionEntry storage entry = entries[0];
        if (entry.proxyEntryHash != crossChainCallHash) revert EntryHashMismatch();

        emit IncomingCrossChainCallExecuted(
            crossChainCallHash,
            inbound.isStatic,
            inbound.sourceAddress,
            inbound.sourceRollupId,
            inbound.targetAddress,
            inbound.value,
            inbound.gas,
            inbound.data
        );

        // Same consumption signal the proxy-driven path emits, so a log reader sees every entry
        // that ran regardless of which entry point drove it.
        emit ExecutionConsumed(crossChainCallHash, 0);

        // 3. Execute `entries[0]`. Only `_currentEntryIndex` needs setting: `_rollingHash` and `_executing`
        //    start at zero in each transaction and `_executeEntry` clears them when an entry ends;
        //    `_executeEntry` zeroes `_lastOutgoingCallConsumed` itself.
        _currentEntryIndex = 0;
        _executeEntry(entry);

        // 4. Advance past entries[0] so follow-up `executeCrossChainCall`s don't re-consume it.
        //    SYSTEM_ADDRESS is not reentry-reachable so no `_insideExecution()` guard is needed.
        entryIndex = 1;

        // 5. Deliver the saved outcome; `success == false` reverts the whole delivery. No candidate retry:
        //    `entries[0]` is the one inbound call.
        bytes memory returnData = entry.returnData;
        if (!entry.success) _revertWith(returnData);
        return returnData;
    }

    // ──────────────────────────────────────────────
    //  Internal execution
    // ──────────────────────────────────────────────

    /// @notice The unified reentrant (outgoing) table a proxy re-entry resolves against — always the
    ///         entry currently in `_executeEntry`. L2 has a single `entries` table, so the
    ///         transient `_currentEntryIndex` indexes it directly. A reverted sub-execution shares the
    ///         same table for its own reentrant calls, disambiguated by the `_rollingHash` folded into
    ///         each `expectedOutgoingHash`.
    /// @return Storage reference to the current entry's expected outgoing-call table.
    function _getExpectedOutgoingCalls() internal view returns (ExpectedOutgoingCrossChainCall[] storage) {
        return entries[_currentEntryIndex].expectedOutgoingCalls;
    }

    /// @notice Resolves a reentrant (outgoing) CALL against the current entry's `expectedOutgoingCalls`.
    /// @dev Expected calls are content-addressed by
    ///      `expectedOutgoingHash == keccak256(crossChainCallHash, _rollingHash)`, where `_rollingHash`
    ///      folds every surviving prior call and incoming call, so it pins the execution point.
    ///      The scan walks strictly forward from `_lastOutgoingCallConsumed`. Static expected calls can't
    ///      match here — their `crossChainCallHash` folds `isStatic = true`; the proxy routes reentrant
    ///      STATICCALLs to `staticCrossChainCall`.
    ///      Candidate retry: several expected calls can match, each predicting a different outcome. Each
    ///      is tried in its own `_attemptNestedCall` self-call: on any failure it is undone and the next
    ///      one is tried; the first that checks out delivers its saved result. If none does,
    ///      CALL_NOT_FOUND is folded so the entry reverts at its own rolling-hash check.
    /// @param crossChainCallHash Outgoing call identity to bind to the current rolling hash for lookup.
    /// @return Matched successful call's return data, or empty bytes after marking a missing call.
    function _consumeNestedCall(bytes32 crossChainCallHash) internal returns (bytes memory) {
        ExpectedOutgoingCrossChainCall[] storage expectedCalls = _getExpectedOutgoingCalls();
        bytes32 expectedOutgoingHash = _computeExpectedL1toL2Hash(crossChainCallHash, _rollingHash);

        for (uint256 i = _lastOutgoingCallConsumed; i < expectedCalls.length; i++) {
            ExpectedOutgoingCrossChainCall storage expectedCall = expectedCalls[i];
            if (expectedCall.expectedOutgoingHash != expectedOutgoingHash) continue;

            try this._attemptNestedCall(i, crossChainCallHash) {}
            catch {
                // The attempt was reverted: try the next match.
                continue;
            }

            // Entry was executed correctly, deliver the saved outcome.
            bytes memory returnData = expectedCall.returnData;
            if (!expectedCall.success) _revertWith(returnData);

            // Success: fold NESTED_END into the rolling hash and return the saved return data.
            _rollingHashNestedEnd();
            return returnData;
        }

        // No expected call checked out. Recorded once, after the loop, since every rejected attempt was undone.
        // CALL_NOT_FOUND is a distinct tag from the CALL_END(true, "") folded for a normal empty return, so it
        // can't be forged as one. ContextResult carries it across deliberate revert spans; an ordinary
        // enclosing revert rolls back the marker with the rest of that frame.
        _rollingHashCallNotFound(crossChainCallHash);
        return "";
    }

    /// @notice Tries one matching expected call: runs its `incomingCalls` and checks the resulting hash against
    ///         its `rollingHash`. Runs in its own self-call so a rejected attempt is fully undone.
    /// @dev Never reverts with the saved `returnData` (the caller delivers it), and application reverts are
    ///      captured by the low-level call, so a failure here comes from manager code or running out of gas.
    /// @param index Candidate position in the current entry's `expectedOutgoingCalls`.
    /// @param crossChainCallHash Outgoing call identity folded into NESTED_BEGIN.
    function _attemptNestedCall(uint256 index, bytes32 crossChainCallHash) external onlySelf {
        // Consume this expected call first, so reentrant calls made by its `incomingCalls` only match later ones.
        _lastOutgoingCallConsumed = index + 1;

        // The table lives in storage, so the expected call is read here by index.
        ExpectedOutgoingCrossChainCall storage expectedCall = _getExpectedOutgoingCalls()[index];

        // Fold NESTED_BEGIN and run the calls this expected call predicts.
        _rollingHashNestedBegin(crossChainCallHash);
        _processIncomingCalls(expectedCall.incomingCalls);

        // Wrong prediction: revert so the caller undoes this attempt and tries the next matching expected call.
        if (_rollingHash != expectedCall.rollingHash) revert RollingHashMismatch();
    }

    /// @notice Finds and executes the next entry for this call, then returns or reverts with its saved result.
    /// @dev Forward-scans from `entryIndex`, skipping entries whose `proxyEntryHash` doesn't match.
    ///      Candidate retry: several entries can match the same call, each predicting a different outcome.
    ///      They are tried in order, each in its own `_attemptExecuteEntry` self-call: on a failure
    ///      everything the attempt did is undone and the next one is tried; the first that checks out wins.
    ///      Application reverts are captured by the low-level call, so an attempt only fails with an EEZL2
    ///      error or out of gas. Running out of gas in the attempt itself (empty revert data) stops the
    ///      search. Running out deeper inside it fails with an EEZL2 error and the next match is tried,
    ///      so the caller's gas could change which matching entry runs. This must never happen on L2:
    ///      the system loads one table per transaction and must not include such alternatives.
    ///      If every match fails, the last failure is re-raised; with no match at all, `EntryNotFound`.
    /// @param crossChainCallHash The `proxyEntryHash` the entry must carry
    /// @param callGas Outgoing call's gas-hash field, included in EntryNotFound if lookup fails.
    /// @return The entry's pre-computed return data
    function _consumeAndExecute(bytes32 crossChainCallHash, uint64 callGas) internal returns (bytes memory) {
        uint256 length = entriesLength;

        // Last failed attempt's revert data; never empty once set.
        bytes memory lastRevert;
        for (uint256 i = entryIndex; i < length; i++) {
            ExecutionEntry storage entry = entries[i];
            // Skip entries whose call hash doesn't match.
            if (entry.proxyEntryHash != crossChainCallHash) continue;

            // If it matches, try to execute that entry.
            try this._attemptExecuteEntry(i) {}
            catch (bytes memory reason) {
                // No revert reason means out of gas: stop and revert with empty data.
                if (reason.length == 0) _revertWith(reason);

                // Entry didn't execute properly: try the next match.
                lastRevert = reason;
                continue;
            }

            // The entry was found: deliver its saved outcome.
            bytes memory returnData = entry.returnData;

            // Revert in case of success == false, otherwise return.
            if (!entry.success) _revertWith(returnData);
            return returnData;
        }

        // Every match failed: re-raise the last failure. No match at all: `EntryNotFound`.
        if (lastRevert.length != 0) _revertWith(lastRevert);
        revert EntryNotFound(crossChainCallHash, callGas);
    }

    /// @notice Runs one candidate entry in an isolated self-call, so a revert undoes everything it did.
    /// @dev Never reverts with the saved `returnData` (the caller delivers it), and application reverts are
    ///      captured by the low-level call, so a failure here comes from manager code or running out of gas.
    /// @param index Candidate position in `entries`.
    function _attemptExecuteEntry(uint256 index) external onlySelf {
        entryIndex = index + 1;
        ExecutionEntry storage entry = entries[index];

        emit ExecutionConsumed(entry.proxyEntryHash, index);

        _currentEntryIndex = index;
        _executeEntry(entry);

        // Reset the entry pointer now the entry is done (hygiene/symmetry — it's only read
        // mid-`_executeEntry` and always re-set before the next read). On a revert it rolls back to 0.
        _currentEntryIndex = 0;
    }

    /// @notice Seeds the rolling hash, processes the entry's direct calls and verifies the rolling hash.
    ///         The caller delivers the entry's `success` / `returnData`.
    /// @dev `entry.incomingCalls` is only the calls it runs directly (each reentrant frame carries its own
    ///      sub-calls); `_processIncomingCalls` runs the whole array, with early return on gas shortage.
    ///      `_executing` is set true for the whole span (backs `_insideExecution()`) so a reentrant call
    ///      routes through `_consumeNestedCall`.
    ///      Proxy re-entries resolve the reentrant table from storage via `_getExpectedOutgoingCalls()`.
    /// @param entry Stored execution entry whose calls, rolling hash, and expected outcome are processed.
    function _executeEntry(ExecutionEntry storage entry) internal {
        // Flips `_insideExecution()` true; cleared on the success path, rolled back on a revert.
        _executing = true;

        _seedRollingHash(entry.proxyEntryHash); // initial hash: binds the entry identity
        _lastOutgoingCallConsumed = 0;

        // Storage→memory copy of the entry's calls (mirrors L1's by-`memory` processing).
        _processIncomingCalls(entry.incomingCalls);

        // A reentrant no-match folded CALL_NOT_FOUND into the rolling hash, so it surfaces here as a
        // `RollingHashMismatch` — no separate no-match check needed. No reentrant table-length check:
        // the unified `expectedOutgoingCalls` mixes plain-success entries with static / reverted ones
        // (content-addressed, may be unused); completeness of the success entries is enforced by the
        // rolling hash, and an unused entry is inert.
        if (_rollingHash != entry.rollingHash) revert RollingHashMismatch();

        emit EntryExecuted(_currentEntryIndex, _rollingHash, entry.incomingCalls.length, _lastOutgoingCallConsumed);

        _executing = false; // resets _insideExecution() to false
        _rollingHash = bytes32(0); // reset so the next entry's `_seedRollingHash` zero-guard passes
    }

    /// @notice Initializes `_rollingHash` to the entry's BEGIN seed — binds the entry's identity
    ///         (`proxyEntryHash` == its crossChainCallHash) so nested frames inherit it transitively.
    /// @dev Mirrors L1's `_rollingHashEntryBegin` with an empty rollup-update prefix (L2 has no rollup
    ///      updates), keeping the cross-chain hashing scheme identical modulo the dropped updates:
    ///        _rollingHash = keccak(bytes32(0), proxyEntryHash)
    /// @param proxyEntryHash Entry identity used to seed the initially empty rolling hash.
    function _seedRollingHash(bytes32 proxyEntryHash) internal {
        if (_rollingHash != bytes32(0)) revert RollingHashNotCleared();
        _rollingHash = keccak256(abi.encodePacked(bytes32(0), proxyEntryHash));
    }

    /// @notice Runs `calls` in an isolated context that always reverts (force-revert span executor).
    ///         Receives the span slice by `memory` (ABI-encoded across the self-call) since a
    ///         `storage` ref can't cross an external boundary; walks the slice, possibly stopping on gas shortage.
    /// @param calls Call span to execute before reverting with the resulting hash and outgoing-call cursor.
    function executeInContextAndRevert(CrossChainCall[] memory calls) external onlySelf {
        _processIncomingCalls(calls);
        revert ContextResult(_rollingHash, _lastOutgoingCallConsumed);
    }

    /// @notice Walks the `calls` array until completion or gas shortage (the calls an entry runs
    ///         directly, a reentrant frame's own calls, or a force-revert span slice), walked by a
    ///         plain LOCAL index, folding the rolling hash.
    /// @dev The index is a local, not transient: it auto-survives a reentrant proxy call (the outer
    ///      stack is preserved across the return), so there's nothing to save/restore for the
    ///      incoming-call position. L2 has no ether accounting (unlike L1), so this returns nothing.
    /// @param calls Ordered incoming calls for this entry, nested frame, or force-revert span.
    function _processIncomingCalls(CrossChainCall[] memory calls) internal {
        for (uint256 i = 0; i < calls.length;) {
            // Reject this manager as a destination to prevent re-entry with an authorized proxy's identity.
            _validateCallDestination(calls[i].targetAddress);

            uint256 revertNextNCalls = calls[i].revertNextNCalls;

            if (revertNextNCalls == 0) {
                CrossChainCall memory cc = calls[i];

                // Fold the call's identity (target on this L2 = ROLLUP_ID, source = its rollup) into CALL_BEGIN.
                _rollingHashCallBegin(
                    computeCrossChainCallHash(
                        cc.isStatic,
                        cc.sourceAddress,
                        cc.sourceRollupId,
                        cc.targetAddress,
                        ROLLUP_ID,
                        cc.value,
                        ZERO_CALL_GAS,
                        cc.data
                    )
                );

                address sourceProxy = getOrCreateCrossChainProxy(cc.sourceAddress, cc.sourceRollupId);

                bytes memory payload =
                    abi.encodeCall(ICrossChainProxy.executeOnBehalf, (cc.targetAddress, cc.gas, cc.data));

                // Check if the context has enough gas.
                if (!_hasEnoughCallGas(cc.gas, payload.length, cc.value)) {
                    _rollingHashCallInsufficientGas();
                    return;
                }

                // Use available gas when no cap is set.
                uint256 callGas = cc.gas == 0 ? gasleft() : cc.gas;

                bool success;
                bytes memory retData;
                if (cc.isStatic) {
                    // Read-only dispatch: STATICCALL carries no value and reverts on any state write.
                    // A static call loaded with value is malformed — reject it rather than drop the value.
                    if (cc.value != 0) revert StaticCallWithValue();
                    (success, retData) = sourceProxy.staticcall{gas: callGas}(payload);
                } else {
                    (success, retData) = sourceProxy.call{gas: callGas, value: cc.value}(payload);
                }

                _rollingHashCallEnd(success, retData);
                emit CallResult(_currentEntryIndex, i, success, retData);
                i++;
            } else {
                // Force-revert span: the next `n` calls (this one included) run with their actual outcomes, then have
                // their state rolled back. Run them in an isolated self-call that always reverts; its
                // committed-to-`_rollingHash` and reentrant-consumption escape via `ContextResult` and
                // are restored here, while the EVM discards the state. A no-match inside the span is
                // already folded into that `_rollingHash`, so it rides out with no separate flag.
                if (i + revertNextNCalls > calls.length) {
                    revert RevertSpanOutOfBounds(i, revertNextNCalls, calls.length);
                }
                // Zero the trigger's span marker in our throwaway memory copy (the span references it),
                // so the isolated re-run reads it as a normal call instead of recursing into the span.
                // `calls` is a per-frame copy (from storage, or ABI-decoded by a self-call), so the write
                // cannot leak into another candidate attempt.
                calls[i].revertNextNCalls = 0;

                CrossChainCall[] memory revertedSpan = new CrossChainCall[](revertNextNCalls);
                for (uint256 j; j < revertedSpan.length; j++) {
                    revertedSpan[j] = calls[i + j];
                }
                try this.executeInContextAndRevert(revertedSpan) {}
                catch (bytes memory revertData) {
                    (_rollingHash, _lastOutgoingCallConsumed) = _decodeContextResult(revertData);
                }
                emit CallsReverted(_currentEntryIndex, i, revertNextNCalls);
                i += revertNextNCalls; // skip past the span — its calls ran inside the self-call
            }
        }
    }

    // ──────────────────────────────────────────────
    //  Static entries
    // ──────────────────────────────────────────────

    /// @notice Resolves a pre-computed static entry.
    /// @dev Inside an execution: scans the active entry's unified `expectedOutgoingCalls` for an entry
    ///      whose `expectedOutgoingHash` matches `keccak256(crossChainCallHash, _rollingHash)` — the
    ///      same content-addressed key the reentrant CALLs use. The `crossChainCallHash` here folds
    ///      `isStatic = true`, so only static entries can match. Outside: scans the `staticEntries`
    ///      pool for a matching `crossChainCallHash` and live `entryIndex`, gated on
    ///      `lastLoadBlock == block.number`. tload works in static context, so
    ///      the transient tracking variables are readable.
    ///      Rows are tried in order: the first whose results match its `rollingHash` resolves.
    /// @param sourceAddress The original caller address (msg.sender as seen by the proxy)
    /// @param callData The original calldata sent to the proxy
    /// @return The pre-computed return data
    function staticCrossChainCall(address sourceAddress, bytes calldata callData) external view returns (bytes memory) {
        (address destAddress, uint64 destRid) = _validateProxyAndGetDestinationInfo();

        // Static outgoing calls use the same gas-keying policy as mutable outgoing calls.
        // Sample after proxy validation/storage reads, before lookup; no value transfer applies.
        uint64 callGas = USE_GAS_LEFT ? uint64(gasleft()) : 0;
        bytes32 crossChainCallHash = computeCrossChainCallHash(
            IS_STATIC,
            sourceAddress,
            ROLLUP_ID,
            destAddress,
            destRid,
            0, // value is always 0 in static context
            callGas,
            callData
        );

        // Nested: the active entry's unified reentrant table, content-addressed by `expectedOutgoingHash`.
        // `crossChainCallHash` was computed with `isStatic = true`, so it can only match a static entry.
        // A STATICCALL cannot mutate the cursor, so a static read is position-pinned by the rolling hash
        // rather than consumed.
        if (_insideExecution()) {
            bytes32 expectedOutgoingHash = _computeExpectedL1toL2Hash(crossChainCallHash, _rollingHash);
            // Forward scan from the cursor — same strict-forward window as `_consumeNestedCall`
            // (a static read cannot advance the cursor, but it still only matches at/after it).
            ExpectedOutgoingCrossChainCall[] storage expectedCalls = _getExpectedOutgoingCalls();
            for (uint256 i = _lastOutgoingCallConsumed; i < expectedCalls.length; i++) {
                ExpectedOutgoingCrossChainCall storage expectedCall = expectedCalls[i];
                if (expectedCall.expectedOutgoingHash == expectedOutgoingHash) {
                    if (_resolveStaticEntry(
                            expectedCall.incomingCalls,
                            expectedCall.rollingHash,
                            expectedCall.success,
                            expectedCall.returnData
                        )) {
                        return expectedCall.returnData;
                    }
                }
            }
            revert EntryNotFound(crossChainCallHash, callGas);
        }

        // Top-level: same-block pool, matched by hash and the current entry cursor.
        for (uint256 i = 0; i < staticEntriesLength; i++) {
            StaticExecutionEntryL2 storage staticEntry = staticEntries[i];
            if (staticEntry.proxyEntryHash == crossChainCallHash && staticEntry.expectedEntryIndex == entryIndex) {
                if (_resolveStaticEntry(
                        staticEntry.incomingCalls, staticEntry.rollingHash, staticEntry.success, staticEntry.returnData
                    )) {
                    return staticEntry.returnData;
                }
            }
        }

        revert EntryNotFound(crossChainCallHash, callGas);
    }

    /// @notice Returns false on a callback-hash mismatch so lookup can try the next candidate.
    ///         Empty sub-call arrays hash to zero and are also checked. A matching failed
    ///         entry reverts with its cached data; a matching successful entry returns true.
    /// @param calls Stored read-only sub-calls to replay for this candidate.
    /// @param rollingHash Expected accumulator of the sub-call outcomes.
    /// @param success Whether a matching candidate should return successfully or revert.
    /// @param returnData Cached revert payload used when the hash matches and success is false.
    /// @return True for a matching successful candidate, false for a hash mismatch; a matching failure reverts.
    function _resolveStaticEntry(
        CrossChainCall[] storage calls,
        bytes32 rollingHash,
        bool success,
        bytes memory returnData
    )
        internal
        view
        returns (bool)
    {
        if (_processStaticIncomingCalls(calls) != rollingHash) {
            return false;
        }

        if (!success) {
            assembly {
                revert(add(returnData, 0x20), mload(returnData))
            }
        }
        return true;
    }

    /// @notice Runs the static entry's `calls[]` in static context, folding an untagged rolling hash verified
    ///         against `StaticExecutionEntryL2.rollingHash` / `ExpectedOutgoingCrossChainCall.rollingHash`.
    /// @dev No `revertNextNCalls` handling — there is no state to roll back (== 0 is a prover
    ///      constraint); referenced proxies must already be deployed (CREATE2 is unavailable
    ///      inside a STATICCALL frame).
    /// @param calls Ordered read-only calls, each with zero value and no force-revert span.
    /// @return computedHash Accumulated sub-call outcomes, or zero when calls is empty.
    function _processStaticIncomingCalls(CrossChainCall[] memory calls) internal view returns (bytes32 computedHash) {
        for (uint256 i = 0; i < calls.length; i++) {
            CrossChainCall memory cc = calls[i];

            // Reject this manager as a destination to prevent re-entry with an authorized proxy's identity.
            _validateCallDestination(cc.targetAddress);

            // Dispatch is read-only unconditionally, so the declared flag and value must agree,
            // and a revert span is meaningless (nothing to roll back).
            if (!cc.isStatic) revert NonStaticSubCall();
            if (cc.value != 0) revert StaticCallWithValue();
            if (cc.revertNextNCalls != 0) revert StaticCallWithRevertSpan();

            address sourceProxy = computeCrossChainProxyAddress(cc.sourceAddress, cc.sourceRollupId);
            // STATICCALL to a codeless address silently succeeds — reject so the prover can't pre-hash a no-op.
            if (sourceProxy.code.length == 0) revert StaticCallProxyNotDeployed(sourceProxy);
            bytes memory payload = abi.encodeCall(ICrossChainProxy.executeOnBehalf, (cc.targetAddress, cc.gas, cc.data));

            // Check if the context has enough gas.
            if (!_hasEnoughCallGas(cc.gas, payload.length, 0)) revert InsufficientCallGas(cc.gas);

            // Use available gas when no cap is set.
            uint256 callGas = cc.gas == 0 ? gasleft() : cc.gas;

            (bool success, bytes memory retData) = sourceProxy.staticcall{gas: callGas}(payload);

            computedHash = _rollingHashStaticResult(computedHash, success, retData);
        }
    }

    // ──────────────────────────────────────────────
    //  Internal helpers
    // ──────────────────────────────────────────────

    /// @notice Validates the calling proxy and current-block table load, then returns its destination
    ///         address and rollup.
    /// @return Remote destination address represented by the calling proxy.
    /// @return Remote rollup ID represented by the calling proxy.
    function _validateProxyAndGetDestinationInfo() internal view returns (address, uint64) {
        ProxyInfo storage proxyInfo = authorizedProxies[msg.sender];
        if (!proxyInfo.isProxy) revert UnauthorizedProxy();
        if (lastLoadBlock != block.number) revert ExecutionNotInCurrentBlock();
        return (proxyInfo.originalAddress, proxyInfo.originalRollupId);
    }

    /// @notice Returns true if currently inside a cross-chain call execution
    /// @return True while an execution entry is being processed.
    function _insideExecution() internal view returns (bool) {
        return _executing;
    }

    /// @notice This L2's own network — `createCrossChainProxy` may not proxy a local address.
    /// @return ROLLUP_ID, the configured identifier of this L2.
    function _getRollupId() internal view override returns (uint64) {
        return ROLLUP_ID;
    }
}
