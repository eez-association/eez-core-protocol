# L1/L2 Sync Smart Contracts

## Project Overview

This is a Foundry-based Solidity project implementing smart contracts for L1/L2 rollup synchronization. The system allows L2 executions to be verified and executed on L1 using ZK proofs, and on L2 via system-loaded execution tables.

EARLY-STAGE IMPLEMENTATION — not audited, interfaces and storage layout still in flux.

`src/periphery/` (Bridge, WrappedToken and defiMock) contains test fixtures outside the core protocol.

## Build & Test Commands

```bash
forge build          # Compile contracts
forge test           # Run all tests
forge test -vvv      # Run tests with verbose output
forge fmt            # Format code
```

## Architecture

### Core Contracts

- **EEZ.sol** (L1): Central registry and execution manager. Manages per-rollup roots and ether balances, verifies multi-prover batches via `postAndVerifyBatch`, queues `ExecutionEntry`s into per-rollup queues, runs the `IMetaCrossChainReceiver` hook for in-tx consumption, and executes cross-chain calls with rolling-hash verification. Holds no per-rollup policy — that lives in each rollup's own manager contract.
- **base/EEZBase.sol**: Direction-neutral shared base for both managers. Rolling-hash tag constants and fold helpers, the `_rollingHash` accumulator, the `_currentEntryIndex` transient pointer, the `authorizedProxies` registry, CREATE2 proxy creation (`createCrossChainProxy`, `getOrCreateCrossChainProxy`, `computeCrossChainProxyAddress`), `computeCrossChainCallHash`, `_computeExpectedL1toL2Hash`, and the `ContextResult` revert transport (`_decodeContextResult`).
- **L2/EEZL2.sol**: L2-side manager. No proofs, no rollup registry, no state deltas — a trusted `SYSTEM_ADDRESS` loads execution tables (`loadExecutionTable`) or drives an inbound call atomically (`executeIncomingCrossChainCall`); entries are consumed sequentially via proxy calls in the same block they were loaded.
- **interfaces/IEEZ.sol** + **interfaces/IEEZL2.sol**: Per-side execution structs (see Naming below). L1 structs carry state deltas and per-rollup routing; L2 structs are leaner.
- **rollupContract/Rollup.sol** + **interfaces/IRollup.sol** (`IRollupContract`): Per-rollup policy manager. The reference Rollup binds its EEZ address in the constructor and initializes proxy ownership, proof systems, vkeys and threshold through `initialize`. Registration requires the current owner. Each batch queries `checkProofSystemsAndGetVkeys` and `getCustomData`; the registered manager can call `EEZ.setRoot` under the registry's execution and block guards.
- **interfaces/IProofSystem.sol**: `verify(bytes proof, bytes32 publicInputsHash) returns (bool)` — proof verifier interface.
- **interfaces/IMetaCrossChainReceiver.sol**: The callback lets the poster consume immediate entries during `postAndVerifyBatch`; the poster must have code when the hook is required.
- **proxy/EEZCrossChainBeaconProxy.sol**: OZ `BeaconProxy` deployed via CREATE2 for each remote address/rollup pair. The deploying EEZ (or EEZL2) is the beacon: each call reads `getCrossChainProxyImplementation()` from it, so upgrading EEZ upgrades all proxies.
- **base/CrossChainProxy.sol**: Shared implementation of those proxies, compiled for Osaka. Routes application calls to EEZ and EEZ-authorized calls to local targets. Reads the EEZ address from the proxy's ERC-1967 beacon slot.

### Naming conventions

**Entry vs execution**: "entry" is the stored data (an `ExecutionEntry` / `StaticExecutionEntry` in a table or queue — `entryQueue`, `_transientEntries`, `staticEntryQueue`); "execute"/"execution" is the act of running one (`_executeEntry`, `_consumeAndExecuteEntry`, `_insideExecution()`, events/errors like `ExecutionConsumed` / `ExecutionNotFound` that describe the act requested at the call site). Same split on the static side: "static entry" is the data, "static call" is the act (`staticCrossChainCall`).

**Per-side direction**: the execution structs are split per side and named directionally:

- **L1 (IEEZ.sol)** uses absolute direction: `L2ToL1Call` / `l2ToL1Calls` (calls executed on L1), `ExpectedL1ToL2Call` / `expectedL1ToL2Calls` (pre-computed reentrant calls leaving L1), cursor `_lastL1ToL2CallConsumed`.
- **L2 (IEEZL2.sol)** uses self-relative direction (the counterparty may be L1 OR another L2, so absolute names would often be wrong): `CrossChainCall` / `incomingCalls` (calls executed on this L2 for remote callers), `ExpectedOutgoingCrossChainCall` / `expectedOutgoingCalls` (pre-computed reentrant calls leaving this L2), cursor `_lastOutgoingCallConsumed`.

The rolling-hash frame vocabulary (`NESTED_BEGIN`/`NESTED_END`, `_consumeNestedCall`, `_attemptNestedCall`) is shared and direction-neutral — a protocol constant across both chains.

### Data Types (L1 — IEEZ.sol)

```solidity
struct RollupUpdate {
    uint64  rollupId;
    uint192 newEtherBalance; // closing L1 ETH balance for this rollup; packs with rollupId
    bytes32 currentRoot;   // expected pre-state; checked against rollups[rid].root
    bytes32 newRoot;       // post-execution root
}

struct L2ToL1Call {
    uint16  revertNextNCalls; // >0 force-reverts the next N calls (this one included)
    bool    isStatic;         // dispatch via STATICCALL (read-only, no value)
    uint64  gas;              // manager-to-proxy gas budget, including proxy overhead; 0 = uncapped
    address sourceAddress;    // originating address on the source rollup
    uint64  sourceRollupId;
    address targetAddress;    // call target on L1
    uint256 value;            // ether to send (0 when isStatic)
    bytes   data;
}

struct ExpectedL1ToL2Call {   // ONE unified reentrant table: SUCCESS, STATIC, and REVERTED kinds
    bytes32      expectedL1toL2Hash;          // position key: keccak256(crossChainCallHash, _rollingHash at fire point)
    L2ToL1Call[] l2ToL1Calls;                 // the reentrant frame's OWN sub-calls, processed in order (subject to gas checks)
    bytes32      rollingHash;                 // STATIC: untagged fold of the sub-calls; SUCCESS / REVERTED: entry `_rollingHash` after NESTED_BEGIN + sub-calls, before NESTED_END
    bool         success;                     // false ⇒ the reentrant call reverts with returnData
    bytes        returnData;
}

struct ExecutionEntry {
    RollupUpdate[]         rollupUpdates;         // the entry's true state transition (≥1, enforced on-chain)
    bytes32              proxyEntryHash;      // hashed inbound call; bytes32(0) = pure L2 tx (executeL2Txs)
    L2ToL1Call[]         l2ToL1Calls;         // the entry's TOP-LEVEL calls (reentrant frames carry their own)
    ExpectedL1ToL2Call[] expectedL1ToL2Calls; // unified reentrant table
    bytes32              rollingHash;         // expected hash after all calls + nestings
    uint64               destinationRollupId; // routes to a per-rollup queue
    bool                 success;             // false ⇒ entry runs, verifies, then reverts with returnData
    bytes                returnData;
}

struct ExpectedRootPerRollup {
    uint64  rollupId;
    bytes32 root;      // must equal live rollups[rid].root
}

struct StaticExecutionEntry {  // TOP-LEVEL static entry — read-only, resolved outside any execution
    ExpectedRootPerRollup[] expectedRoots; // root pins — part of the MATCH predicate (full scan)
    bytes32      proxyEntryHash;
    L2ToL1Call[] l2ToL1Calls;   // read-only sub-calls run via STATICCALL during resolution
    bytes32      rollingHash;   // untagged static schema: keccak(prev, success, retData)
    uint64       destinationRollupId;
    bool         success;       // false ⇒ resolution reverts with returnData
    bytes        returnData;
}
```

There is no flat-array partition: every reentrant frame carries its own `l2ToL1Calls[]` sub-array, processed in order (subject to gas checks). The unified `expectedL1ToL2Calls[]` table is content-addressed — `expectedL1toL2Hash == keccak256(crossChainCallHash, _rollingHash)` binds each reentrant result to the recorded hash context; local writes and rolled-back calls can leave that context unchanged, and `crossChainCallHash` folds `isStatic`, so static reads key distinctly from state-changing calls.

Prover obligation (L1): `rollupUpdates` must be the entry's true state transition; at least one `RollupUpdate` is enforced on-chain (`EntryHasNoRollupUpdates`), and every rollup an entry touches (destination + every call's source) must be in its `rollupUpdates` set (proxy protection). L2Tx entries (`proxyEntryHash == 0`) have no proxy consumer, so they must be canonical: `success == true`, empty `returnData` — checked defensively at batch validation (`L2TxEntryNotCanonical`).

Ether (L1): `newEtherBalance` is the rollup's absolute closing balance; L1 checks only the aggregate (`Σ newEtherBalance == _entryTotalAvailableEther`, `EtherBalanceMismatch`), never per rollup, because direct L2-to-L2 transfers move balances without any L1 flow. Circuit obligations per entry, for every participating rollup's circuit: (1) witness every value transfer of the entry, including direct L2-to-L2 transfers; (2) enforce its own opening, `newEtherBalance_self − net_flows_self ==` the L1 balance committed in its own state root; (3) derive every participant's opening `newEtherBalance_X − net_flows_X` and reject the entry if any running balance goes below zero, counting only surviving flows (rolled-back spans and `success == false` frames do not count). Composers must know each rollup's live L1 balance (plus earlier entries in the same root chain) to build an entry. L1 ether held outside every rollup balance (e.g. force-sent) cannot be spent by entries (`docs/CAVEATS.md`).

### Data Types (L2 — IEEZL2.sol)

Leaner: no `RollupUpdate`, no `destinationRollupId`, no `expectedRoots`.

```solidity
struct CrossChainCall {       // same field layout as L1's L2ToL1Call
    uint16  revertNextNCalls;
    bool    isStatic;
    uint64  gas;
    address sourceAddress;
    uint64  sourceRollupId;
    address targetAddress;
    uint256 value;
    bytes   data;
}

struct ExpectedOutgoingCrossChainCall {   // unified reentrant table, mirrors L1's ExpectedL1ToL2Call
    bytes32          expectedOutgoingHash;         // keccak256(crossChainCallHash, expectedRollingHash)
    CrossChainCall[] incomingCalls;                // the frame's own sub-calls
    bytes32          rollingHash;                  // same meaning as L1's ExpectedL1ToL2Call.rollingHash
    bool             success;
    bytes            returnData;
}

struct ExecutionEntry {
    bytes32                          proxyEntryHash;        // inbound call hash; zero loads but never matches (no executeL2Txs on L2)
    CrossChainCall[]                 incomingCalls;         // TOP-LEVEL calls
    ExpectedOutgoingCrossChainCall[] expectedOutgoingCalls; // unified reentrant table
    bytes32                          rollingHash;
    bool                             success;               // false ⇒ entry runs, verifies, then reverts
    bytes                            returnData;
}

struct StaticExecutionEntryL2 { // TOP-LEVEL static entry — hash + live entry cursor, same block as load
    uint256          expectedEntryIndex; // must equal entryIndex at lookup
    bytes32          proxyEntryHash;
    CrossChainCall[] incomingCalls;  // read-only sub-calls run via STATICCALL
    bytes32          rollingHash;    // untagged static schema
    bool             success;
    bytes            returnData;
}
```

Prover obligation (L2): in `executeIncomingCrossChainCall`, `entries[0].incomingCalls[0]` must equal the call that actually arrived from the source rollup, and funding must cover incoming transfers under an explicit node/circuit inventory policy (pooled balance survives replacement; no per-table ledger or per-load equality check) (full list: CORE §A.1, "Prover constraints"). On-chain the contract checks internal consistency: `entries[0].proxyEntryHash` equals the hash of `incomingCalls[0]` (non-empty; folds its own `gas`). `entries[0]` stays fully general — `success == false` reverts the whole delivery; `revertNextNCalls` on the inbound call rolls back its destination effects while the delivery commits. A direct L2→L2 call later erased on its source must also have its effects on the target rolled back; local blob replay models this as a rollback span inside a committed inbound delivery, and which units are delivered live is up to the system integration (CORE §A.1). L1-source lookups — a top-level static read, an L1→L2 call that reverts on L2, or one whose L1 frame is reverted afterwards — are never delivered: the composer signs the predicted return/revert data, nothing is applied on L2 and the root does not move.

### L1 batch struct

```solidity
struct RollupIdWithProofSystems {
    uint64   rollupId;
    uint64[] proofSystemIndexes;   // strictly increasing indices into the batch's proofSystems[]
    bytes32 builderData;         // opaque per-rollup input to getCustomData
}

struct ProofSystemBatchPerVerificationEntries {
    ExpectedRootPerRollup[] expectedRootPerRollup; // optional composer assertions; mismatch reverts the tx
    ExecutionEntry[]             entries;
    StaticExecutionEntry[]       staticEntries;
    uint256                      immediateEntryCount;        // leading prefix executed this tx (immediate L2Txs + meta-hook entries)
    uint256                      immediateStaticEntryCount;  // leading static entries resolvable this tx via the meta hook
    address[]                    proofSystems;               // batch-global, strictly increasing, no address(0)
    RollupIdWithProofSystems[]   rollupIdsWithProofSystems;  // strictly increasing rollupIds
    uint256[]                    blobIndices;                // tx-level EIP-4844 blobs this batch consumes
    bytes                        callData;                   // batch-scoped calldata
    bytes[]                      proofs;                     // one per proofSystems entry
    bool                         bindMsgSenderInPublicInput; // true = fold msg.sender into the public input (front-run protection)
}
```

`immediateEntryCount` / `immediateStaticEntryCount` are UNPROVEN dispatch params — not folded into the public input, so the immediate/persistent split can be re-tuned without re-proving.

An `ExecutionEntry` carries a `success` flag: when false the entry is run, verified, then reverted with `returnData` so all of its state effects roll back (the caller may try/catch). Reverting REENTRANT calls are `success == false` rows in the unified reentrant table; a top-level reverting READ is a `StaticExecutionEntry { success: false }`. Inner naturally-reverting calls are still expressible: the proxy `.call` returns `(false, retData)` and the rolling hash captures it via `CALL_END`.

Cross-chain call hash (`EEZBase.computeCrossChainCallHash`, shared by both managers):

```solidity
keccak256(abi.encode(isStatic, sourceAddress, sourceRollupId, targetAddress, targetRollupId, value, callGas, data))
```

`callGas` is zero except for L2 inbound identity, which binds `incomingCalls[0].gas`, and L2 outgoing calls when `USE_GAS_LEFT` is enabled. Outgoing mutable calls sample gas after proxy authorization, the block check and value transfer; static calls sample after proxy authorization. With the flag disabled, outgoing hashes are gas-independent. L2's mutable `CrossChainCallExecuted` event records the sampled value.

With `useGasLeft = true`, simulation and execution must agree on gas at the sampling point. Shared fixtures use `false`; `GasProbe.t.sol` exercises observed-gas keying.

### Key Functions (L1 — EEZ)

1. **registerRollup(address rollupContract, bytes32 initialRoot) → uint64 rollupId** — caller pre-deploys an `IRollupContract` manager, then registers it. Registry assigns a fresh id and fires `rollupContractRegistered(rollupId, msg.sender)` once on the manager, which authorizes the registrant (the reference Rollup requires its owner).
2. **postAndVerifyBatch(batch)** — validates and verifies the batch, resets participating queue bounds, executes leading immediate L2Tx entries, invokes the poster's meta hook, publishes deferred entries, and clears batch-scoped storage. A nonempty caught immediate failure emits `L2TxSkipped`; empty revert data or an all-failed leading run aborts the post. Root pins are checked again at consumption. See CORE §B.1 for dispatch constraints.
3. **executeCrossChainCall(sourceAddress, callData)** — payable entry point for proxies. Computes the call hash with `sourceRollupId = MAINNET_ROLLUP_ID` and tracks ether via `_entryTotalAvailableEther`. Top-level → forward-scan the routed rollup's queue from its cursor (`_entryMatches`: `proxyEntryHash` + `destinationRollupId` + live `currentRoot` pins, skipping non-matching candidates; only the active batch table during the meta hook), trying each match in an isolated `_attemptExecuteEntry` until one validates (a failed attempt is undone and the next match tried; out of gas in the attempt itself stops the scan; if every match fails, the last failure is re-raised); reentrant (`_insideExecution()`) → `_consumeNestedCall` against the unified reentrant table.
4. **executeL2Txs(uint64 rollupId)** — permissionless. Forward-scans `rollupId`'s queue for the next matching `proxyEntryHash == bytes32(0)` entry and executes it. Not callable mid-execution.
5. **staticCrossChainCall(sourceAddress, callData)** — view. Inside an execution: forward-scans the active host's unified `expectedL1ToL2Calls` for `expectedL1toL2Hash == keccak256(crossChainCallHash, _rollingHash)` (the static-kind key; position-pinned, not consumed). Outside: scans the transient pool while a batch is mid-flight, else the routed rollup's `staticEntryQueue`, matching `proxyEntryHash` + `destinationRollupId` + live root pins (full scan). Runs cached sub-calls in static context, then returns `returnData` or reverts with it (when `!success`).
6. **setRoot(uint64 rollupId, bytes32 newRoot)** — manager-only (caller must equal `rollups[rid].rollupContract`). Reverts `RollupBatchActiveThisBlock` if the rollup had a verified batch this block.
7. **Views**: `lastVerifiedBlock(rid)`, `queueLength(rid)`, `entryQueueIndex(rid)`.

### Key Functions (L2 — EEZL2)

Constructor: `EEZL2(uint64 rollupId, address systemAddress, bool useGasLeft, address recoveryAddress, address crossChainProxyImplementation)`. Rollup ID and recovery address must be nonzero; the proxy implementation must have code (as in `EEZ(recoveryAddress, crossChainProxyImplementation)`). The trusted system caller loads tables and receives outgoing value; `RECOVERY_ADDRESS` receives prefunded-proxy sweeps. `USE_GAS_LEFT` selects observed-gas or zero-gas outgoing identity.

1. **loadExecutionTable(entries, staticEntries)** — system-only, payable (`msg.value` adds pooled system funding; unused balance survives replacement and aggregate reconciliation is an external obligation). Resets `entriesLength`, `staticEntriesLength` and `entryIndex`, overwrites the active prefixes of reusable mappings, and sets `lastLoadBlock`. Retained rows beyond the active lengths are never searched. `RECOVERY_ADDRESS` receives prefunded-proxy sweeps independently of outgoing value sent to `SYSTEM_ADDRESS`. Entries are only consumable in the same block (`ExecutionNotInCurrentBlock`).
2. **executeIncomingCrossChainCall(entries, staticEntries)** — system-only, payable (`msg.value` adds pooled system funding; node/circuit accounting must cover actual incoming transfers and residual inventory). Atomically replaces the table and drives `entries[0]` through the call processor; `entries[0].incomingCalls[0]` is the inbound call itself (non-empty enforced) and its hash — folding its own `gas` — must equal `entries[0].proxyEntryHash`.
3. **executeCrossChainCall(sourceAddress, callData)** — same shape as L1, but `sourceRollupId` in the call hash is forced to `ROLLUP_ID`, and any `msg.value` is transferred to `SYSTEM_ADDRESS`. No state deltas, no ether accounting.
4. **staticCrossChainCall(sourceAddress, callData)** — same nested key shape as L1 (unified table, static-kind hash); outside an execution it scans the `staticEntries` pool by `proxyEntryHash` + `expectedEntryIndex == entryIndex`, gated on `lastLoadBlock == block.number`. Both branches skip candidates whose callback-result hashes mismatch. A miss in either branch reverts `EntryNotFound(hash, callGas)` like a mutable miss, so static keys are probeable under `USE_GAS_LEFT`.

Both managers share `createCrossChainProxy` / `computeCrossChainProxyAddress` from EEZBase.

### Multi-prover Model

A batch carries a global strictly-increasing `proofSystems[]` and one `proofs[k]` per proof system. Each participating rollup selects the subset it accepts via `proofSystemIndexes[]` (indices into the global list); the rollup's manager contract validates the subset and returns the per-PS vkeys (`checkProofSystemsAndGetVkeys`), enforcing its own threshold. Verification splits into a shared public input plus a per-PS hash, letting different proof systems attest the same logical batch with their own vkey vectors. Each rollup's opaque `builderData` is passed to its manager's `getCustomData(bytes32)`. The reference manager accepts a uint64 block selector encoded as bytes32 (0 = no context, uint64.max = latest) and rejects larger values; only returned custom data enters the proof commitment; `bindMsgSenderInPublicInput` folds `msg.sender` (or `address(0)`) into the public input for optional front-run protection; `expectedRootPerRollup` lets the composer assert live pre-states (mismatch reverts `ExpectedRootMismatch`).

### Per-Rollup Queue Model

`verificationByRollup[rid]` stores per-rollup execution/static mappings, their active bounds, a consumption cursor and `lastVerifiedBlock`. Every verification resets the bounds and cursor; publishing overwrites slots from zero. Lookups ignore retained inactive rows and require same-block verification. Mutable entries also require live `currentRoot` pins; static entries require live `expectedRoots`. The four `uint64` metadata fields share one slot. During the meta hook, the batch-scoped execution table has one global cursor across participating rollups.

### Rolling Hash

A single `bytes32 rollingHash` per entry covers every call result and every nesting boundary. The accumulator is SEEDED with the entry's identity — L1: `_rollingHashEntryBegin` folds each `(rollupId, currentRoot)` pair then `proxyEntryHash`; L2: `_seedRollingHash` folds `keccak256(0, proxyEntryHash)` — then updated by tagged events (EEZBase):

```
CALL_BEGIN     (1)   keccak256(prev, 0x01, crossChainCallHash)   // binds WHICH call ran
CALL_END       (2)   keccak256(prev, 0x02, success, retData)
NESTED_BEGIN   (3)   keccak256(prev, 0x03, crossChainCallHash)   // start of a reentrant frame
NESTED_END     (4)   keccak256(prev, 0x04)
CALL_NOT_FOUND (5)   keccak256(prev, 0x05, crossChainCallHash)   // reentrant miss
CALL_INSUFFICIENT_GAS (6) keccak256(prev, 0x06)                 // stop the current local array
```

No call/frame index is folded in: the hash is a chain, so order, count, and nesting are already bound — and omitting the index is what lets a `revertNextNCalls` span be processed as a 0-based sub-slice without diverging the hash. Entry validation compares the surviving folds with `entry.rollingHash`. CALL_END binds the dispatched call's outcome and return bytes. NESTED_END folds only the boundary tag; the successful nested answer comes from its row. An ordinary enclosing revert erases the frame's folds. There is no reentrant table-length check — the table is content-addressed and unused rows are inert; completeness of what DID run is enforced by the hash itself. L1 additionally compares the participating rollups' aggregate closing balances with `_entryTotalAvailableEther` (equivalently, `Σ newEtherBalance == opening total + net inbound − successful outbound`). This same unsigned transient total limits outgoing value to the active entry's combined opening rollup balances plus accounted receipts, reserving value before dispatch and restoring it on failed calls or enclosing rollback. Other rollups and unaccounted surplus cannot fund the entry; participating rollups can still share liquidity. Static sub-calls use a separate untagged accumulator (`keccak256(prev, success, retData)`) verified against `StaticExecutionEntry.rollingHash` / a static row's `rollingHash`. See `docs/CORE_PROTOCOL_SPEC.md` §E.

Valid proofs exclude tags 5 and 6 from expected entry/sub-hashes. Ordinary enclosing reverts erase their writes; `ContextResult` transports surviving hash/cursor values across deliberate rollback spans. Mutable processors can stop their local array after `CALL_BEGIN` on a failed gas preflight, before dispatch. Static-result callbacks instead revert `InsufficientCallGas(callGas)`. Full-array descriptions assume no early stop; the estimate excludes new-account costs, returndata processing and remaining entry work.

### `revertNextNCalls`

`revertNextNCalls > 0` is the forced-revert mechanism: the next N calls (the flagged one included) execute with their actual success/failure outcomes and have their EVM state effects rolled back at the protocol layer. The processor slices the span and self-calls `executeInContextAndRevert(slice)`, which reports a completed span by reverting with `ContextResult(rollingHash, reentrantConsumed)` — state rolls back, the cursor and hash escape via the revert payload and are restored by the outer frame. On L1 a validation error or out-of-gas in the span can produce a different payload, wrapped by the decoder in `UnexpectedContextRevert`. A leading immediate L2Tx that propagates this wrapper is skipped. An all-failed leading run reverts the post. Use only for forced reverts (e.g. a call that ran cleanly on the destination but was rolled back in the source's view). Naturally-reverting destinations need `revertNextNCalls = 0` — the proxy `.call` already captures `(false, retData)` into `CALL_END`.

### Success vs failure — where each case lives

| Situation | Use |
|---|---|
| Reentrant call that **succeeds** | unified-table row with `success: true` (`_attemptNestedCall` runs its sub-array and checks the `rollingHash` checkpoint; it then commits and folds NESTED_END) |
| Reentrant call that **reverts** (caller catches with try/catch) | unified-table row with `success: false` (same checkpoint check, then reverted with `returnData`) |
| Reentrant cross-chain **STATICCALL** (read-only) | unified-table row keyed with the static-kind hash (resolved by `staticCrossChainCall`, position-pinned, not consumed) |
| Top-level static read (succeeding or reverting) | pool `StaticExecutionEntry` (`success` as appropriate) |
| Top-level call that **reverts** (state-changing) | `ExecutionEntry { success: false }` — run, verified, then reverted with `returnData` |
| Inner natural revert of a non-reentrant call | plain sub-array call with `revertNextNCalls = 0`; `CALL_END(false, retData)` captures it |
| Successful call(s) whose state must be force-reverted | `revertNextNCalls = N` on the first call of the span |

All three reentrant kinds live in ONE table (`expectedL1ToL2Calls` / `expectedOutgoingCalls`), content-addressed by `keccak256(crossChainCallHash, _rollingHash-at-fire-point)` — the live rolling hash makes the execution position an enforced part of the key, and a reverted sub-execution reuses the host table for its own reentrant calls.

### CREATE2 Address Derivation

```
salt          = keccak256(abi.encodePacked(originalRollupId, originalAddress))
bytecodeHash  = PROXY_INIT_CODE_HASH  // keccak256(PROXY_INIT_CODE_PROVIDER_CONTRACT.getProxyBytecode())
proxyAddress  = address(uint160(uint256(keccak256(0xff || manager || salt || bytecodeHash))))
```

Each manager implementation deploys a `EEZCrossChainBeaconProxyBytecode` provider in the shared base constructor and stores its address as the immutable `PROXY_INIT_CODE_PROVIDER_CONTRACT`. Creation reads the pinned init code from that provider, then executes CREATE2 in the manager context. The provider returns the fixed `EEZCrossChainBeaconProxy` init code; rebuilding does not update it, and changing the `CrossChainProxy` implementation does not move proxy addresses.

`computeCrossChainProxyAddress(originalAddress, originalRollupId)` takes two parameters — no `domain` / `block.chainid` in the salt.

## Documentation

- `docs/CORE_PROTOCOL_SPEC.md` — formal protocol specification.
- `docs/MULTI_PROVER_SPEC.md` — design rationale for the multi-prover model.
- `docs/EXECUTION_ENTRY_SPEC.md` — how to build execution entries.
- `docs/STATIC_ENTRY.md` — static entries + reverted-call resolution semantics.
- `docs/blobs/BLOB_FORMAT_SPEC.md` — wire format for the blobs publishing cross-chain activity.
- `docs/CAVEATS.md` — edge cases.

## Testing

Tests use a `MockProofSystem` that accepts all proofs by default; `setExpectedPublicInputsHash(h)` pins the exact public input the registry must produce (and enables verification), and `setShouldVerify(true)` without a pin rejects everything. `test/Base.t.sol` is the single-PS happy-path fixture; integration tests deploy a per-rollup `Rollup` manager on the fly. L1 unit tests live in `test/EEZ.t.sol`, L2 in `test/EEZL2.t.sol`; two-sided flows in the `IntegrationTest*.t.sol` files. E2E devnet scenarios live under `script/e2e/` (shared helpers in `script/e2e/scenarios/shared/`).

The blob/table framework (`script/blob/` and `test/blob/`) translates between wire messages and execution tables and tests the derived tables on both managers. See `script/blob/README.md` for the DSL and tools, and `test/blob/SCENARIO_CATALOG.md` for scenario coverage.

Shared fixtures deploy `EEZL2` with `useGasLeft = false`, so L2-outgoing hashes fold `callGas = 0` and are pre-computable (`_outgoingCallHash` in `test/BaseL2.t.sol`, `_ccHashL2Out` in `test/IntegrationBase.t.sol`). `test/GasProbe.t.sol` deploys its own `useGasLeft = true` manager and validates the probe recipe for observed-gas keying: probe twice with the same explicit `{gas: ...}` against an empty loaded table and decode the folded `callGas` from `EntryNotFound(hash, callGas)` — the value a later identical call will fold, provided it attaches the same explicit gas (helpers `_probeOutgoing` / `CALL_GAS` in `test/BaseL2.t.sol`).
