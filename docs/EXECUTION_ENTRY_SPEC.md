# Execution Entry Specification

How to correctly build execution entries for L1 (`postAndVerifyBatch`) and L2 (`loadExecutionTable` / `executeIncomingCrossChainCall`).

The protocol uses a **per-frame, sequential** execution model: every entry carries its own array of top-level calls processed in order (L1: `L2ToL1Call[] l2ToL1Calls`; L2: `CrossChainCall[] incomingCalls`), every reentrant frame carries its **own** sub-call array inside one unified expected-reentrant table (L1: `ExpectedL1ToL2Call[] expectedL1ToL2Calls`; L2: `ExpectedOutgoingCrossChainCall[] expectedOutgoingCalls`), and a single `rollingHash` checks the surviving recorded observations at the end. It does not directly hash all local state changes or successful nested saved answers; ordinary enclosing reverts erase their interior folds. See [Core §H.4](CORE_PROTOCOL_SPEC.md#h4-rolling-hash-integrity) and [call-pattern limits](CALL_PATTERN_LIMITS.md).

---

## Entry Structure

```solidity
// L1 (src/interfaces/IEEZ.sol)
struct ExecutionEntry {
    RollupUpdate[]         rollupUpdates;          // the entry's true state transition (≥1, enforced on-chain)
    bytes32              proxyEntryHash;       // inbound proxy-entry call hash; bytes32(0) = L2Tx (immediate / executeL2Txs)
    L2ToL1Call[]         l2ToL1Calls;          // the entry's TOP-LEVEL calls only (reentrant frames carry their own)
    ExpectedL1ToL2Call[] expectedL1ToL2Calls;  // unified reentrant table: SUCCESS / STATIC / REVERTED kinds
    bytes32              rollingHash;          // expected rolling hash over all calls + nestings
    uint64               destinationRollupId;  // routes to a per-rollup queue; must be ∈ rollupUpdates
    bool                 success;              // false ⇒ the entry runs, is verified, then reverts with returnData
    bytes                returnData;           // pre-computed top-level return value (revert payload when !success)
}

// L2 (src/interfaces/IEEZL2.sol) — leaner: single rollup, no state deltas, no per-rollup routing
struct ExecutionEntry {
    bytes32                          proxyEntryHash;        // call identity matched on consumption; the loader also accepts zero
    CrossChainCall[]                 incomingCalls;         // the entry's TOP-LEVEL calls only
    ExpectedOutgoingCrossChainCall[] expectedOutgoingCalls; // unified reentrant (outgoing) table
    bytes32                          rollingHash;
    bool                             success;
    bytes                            returnData;
}
```

The L2 struct does **not** share L1's layout: `rollupUpdates` and `destinationRollupId` are L1-only fields and are dropped entirely on L2 (not just left empty). L2's vocabulary is self-relative directional — `incomingCalls` are cross-chain calls executed on this L2 for a remote caller, `expectedOutgoingCalls` are reentrant calls fired from this L2 — because the counterparty can be L1 or another L2, so absolute names like `l1ToL2Calls` would often be wrong.

A top-level entry can **succeed or revert** — the `success` flag decides. When `success == true`, `executeCrossChainCall` returns `entry.returnData` regardless of inner-call outcomes (a naturally-reverting inner call is captured by `CALL_END(false, retData)` in the rolling hash). When `success == false`, the entry is fully executed and verified (rolling hash, plus the ether invariant on L1), then **everything is reverted** with `returnData` as the revert payload — state deltas, cursor advance, inbound value all roll back, and the caller may `try/catch` the revert. Reverting REENTRANT calls are `success == false` `ExpectedL1ToL2Call`s (L2: `ExpectedOutgoingCrossChainCall`s) inside the entry's unified table, and a top-level reverting **read** is a `StaticExecutionEntry` in the static pool.

Exception — L1 L2Tx entries (`proxyEntryHash == 0`) have no proxy consumer and must be canonical: `success == true`, empty `returnData` (`L2TxEntryNotCanonical` checks this defensively). L2's inbound `entries[0]` stays fully general. Full constraint list: [CORE §A.1, Prover constraints](CORE_PROTOCOL_SPEC.md#prover-constraints).

### Per-rollup queue routing

`destinationRollupId` selects which rollup's queue this entry is loaded into during `postAndVerifyBatch`'s deferred publish. The central `EEZ` registry stores per-rollup queues (`verificationByRollup[rid].entryQueue` and `verificationByRollup[rid].staticEntryQueue`) with a per-rollup cursor (`entryQueueIndex`). Each `postAndVerifyBatch` call carries one `ProofSystemBatchPerVerificationEntries` payload covering one or more rollups; entries are routed by `destinationRollupId` into the matching rollup's queue. Validation requires `destinationRollupId` to be among the entry's own `rollupUpdates` rollups (`EntryDestinationNotInRollupUpdates`), so an entry can only be parked in a queue it actually proved. Deferred cursors advance independently, but entries can still depend on shared rollup roots; a missing transition can block entries in another queue. See `MULTI_PROVER_SPEC.md` for the multi-prover / per-rollup-queue specifics.

### IMMEDIATE entries (`proxyEntryHash == 0` — "L2Tx" entries)

A leading run of the batch's immediate prefix (`entries[0..immediateEntryCount)`) may have `proxyEntryHash == 0`. Each such entry is executed inline by `postAndVerifyBatch` itself, **straight from calldata** (never SSTOREd whole; only its reentrant table is parked transiently), and represents the batch's immediate work — pure L2 transactions or L2 transactions that touch L1. Calls are processed, state deltas are applied, and the rolling hash is verified, all within `postAndVerifyBatch`. Each entry runs in a `try/catch` self-call (`_attemptExecuteImmediateL2Txs`); a nonempty caught revert emits `L2TxSkipped(entryIndex, revertData)` and advances. Empty revert data instead aborts with `ImmediateL2TxOutOfGas(entryIndex)` before emission (empty data does not prove OOG). Any later outer revert discards earlier skip logs. Other hard errors include: a non-empty leading L2Tx run where **every** entry reverted unwinds the whole post (`AllImmediateL2TxsFailed`), and an `immediateEntryCount` whose first deferred entry has zero `proxyEntryHash` is rejected at validation, even when that boundary follows proxy entries (`ImmediateCountStrandsLeadingL2Tx`). Immediate-prefix entries past the leading L2Tx run are meta-hook entries (see the Transaction Model section).

### Proxy-consumed entries and deferred L2Txs

Loaded into `_transientEntries` (the immediate-prefix remainder, consumed via the meta hook) or into per-rollup `verificationByRollup[rid].entryQueue` (entries past `immediateEntryCount`). Consumed by `executeCrossChainCall` or `executeL2Txs(rollupId)`, and only in the block they were posted (`lastVerifiedBlock(rid) == block.number`; mismatch reverts `ExecutionNotInCurrentBlock`). Each call computes the expected cross-chain call hash from the proxy/call-site context (`executeL2Txs` expects `bytes32(0)`) and **forward-scans** the queue from the cursor for the first entry that fully matches (`_entryMatches`): identity (`proxyEntryHash`), routing (`destinationRollupId`), and state preconditions (every `RollupUpdate.currentRoot` equals the live root). Non-matching entries are skipped. A reverted row that still matches is retried and can shadow later rows with the same identity; no match by end of queue reverts `ExecutionNotFound`. While a batch is mid-flight, consumption is routed through `_transientEntries` with one **global** cursor (`_transientEntryIndex`) instead. Cursor advance is per-rollup on the persistent path.

---

## Action Hash

A cross-chain call is identified by its `crossChainCallHash`, computed by the `public pure` helper `computeCrossChainCallHash` on EEZ or EEZL2 (defined in `EEZBase`). `callGas` is `0` at every keying site except L2 inbound binding (`incomingCalls[0].gas`) and calls LEAVING an L2 (`EEZL2.executeCrossChainCall` and `staticCrossChainCall`, top-level `proxyEntryHash` match and nested `expectedOutgoingHash` alike), where `USE_GAS_LEFT` selects the `gasleft()` sampled after proxy validation (else `0`). Gas-independent outgoing mode (`useGasLeft = false`) does not zero the inbound binding: always use `incomingCalls[0].gas` there. Formula, matching-site table, and off-chain helpers: `CORE_PROTOCOL_SPEC.md` §C.

The on-chain contracts reconstruct the hash from the proxy's identity (`originalRollupId`, `originalAddress`) and the live call context (`msg.value`, `callData`, the proxy's caller, `MAINNET_ROLLUP_ID` on L1 or `ROLLUP_ID` on L2).

### Hash semantics by entry point

| Entry point | isStatic | sourceAddress | sourceRollupId | targetAddress | targetRollupId | value | callGas | data |
|---|---|---|---|---|---|---|---|---|
| `executeCrossChainCall` (L1 proxy) | `false` | proxy's caller | `MAINNET_ROLLUP_ID` (0) | proxy's `originalAddress` | proxy's `originalRollupId` | `msg.value` | `0` | original calldata |
| `executeCrossChainCall` (L2 proxy) | `false` | proxy's caller | this L2's `ROLLUP_ID` | proxy's `originalAddress` | proxy's `originalRollupId` | `msg.value` | **`gasleft()` if `USE_GAS_LEFT`, else `0`** | original calldata |
| Reentrant call (matches an `ExpectedL1ToL2Call` on L1 / `ExpectedOutgoingCrossChainCall` on L2) | same as the `executeCrossChainCall` row for the chain making the call | same | same | same | same | same | same | same |
| `executeL2Txs` | n/a — entry has `proxyEntryHash == 0` | — | — | — | — | — | — | — |
| `staticCrossChainCall` (both chains) | `true` | proxy's caller | this chain's rollup ID | proxy's `originalAddress` | proxy's `originalRollupId` | `0` (static is value-free) | L1: `0`; L2: `uint64(gasleft())` if `USE_GAS_LEFT`, else `0` | original calldata |
| `executeIncomingCrossChainCall` (L2, system) | `incomingCalls[0].isStatic` | `incomingCalls[0].sourceAddress` | `incomingCalls[0].sourceRollupId` | `incomingCalls[0].targetAddress` | this L2's `ROLLUP_ID` | `incomingCalls[0].value` | `incomingCalls[0].gas` (independent of `USE_GAS_LEFT`) | `incomingCalls[0].data` |
| Flat-call `CALL_BEGIN` fold (both chains) | `cc.isStatic` | `cc.sourceAddress` | `cc.sourceRollupId` | `cc.targetAddress` | executing chain's ID | `cc.value` | `0` | `cc.data` |

Delivered flat-call `CALL_BEGIN` always folds zero gas on both chains, even when the inbound entry identity folds a nonzero cap. Outgoing L2 mutable sampling follows proxy authorization, the block check and value transfer; outgoing L2 static sampling follows proxy authorization/storage reads. Use the canonical matrix in CORE §C; gas observation is not a state-version or occurrence identifier.

The hash is fully determined by the fields above; nothing else (caller depth, parent frame, position in the entry) feeds into it. The reentrant key also binds the current rolling hash. The same call can repeat its key when the accumulator is unchanged or restored by rollback. Success and revert candidates may therefore share a key.

### Cross-chain hash consistency

Source, inbound-binding and delivered-call hashes need not coincide for the same logical call. They coincide only when all encoded fields, including the site-specific gas value, agree:

- **L1→L2 proxy call** generated by `executeCrossChainCall` on L1 (e.g., user calls B's proxy on L1) has `targetRollupId = L2`, `sourceRollupId = MAINNET (0)`. `executeIncomingCrossChainCall` on L2 recomputes the hash from `entries[0].incomingCalls[0]` (folding its own `gas`; the L1-side key folds `0`, so they coincide when `gas == 0`) and reverts `EntryHashMismatch` if `entries[0].proxyEntryHash` diverges; that the call matches what actually left L1 is an in-circuit obligation.
- **Reentrant L2→L1 call** generated mid-execution on L2 (D calls C's proxy on L2) has `targetRollupId = MAINNET`, `sourceRollupId = L2`. L2 folds its outgoing key (`callGas` = observed gas under `USE_GAS_LEFT`, else `0`) into `NESTED_BEGIN` inside its reentrant frame, while L1 folds `callGas = 0` into `CALL_BEGIN` for the call it actually executes — so the two sides share a hash exactly when the L2 runs `useGasLeft = false` (gas-independent outgoing mode), and diverge only in the `callGas` term otherwise.

The hash inputs alone determine the hash, with no positional or contextual term mixed in. Note the two chains' **rolling hashes** are NOT equal for a mirrored flow: each side folds only the calls that execute on it, and L1 additionally seeds its hash with the entry's state-delta context. The builder must simulate both sides to predict exact `data`, return data, and `value`.

---

## L2ToL1Call (L2: `CrossChainCall`)

```solidity
struct L2ToL1Call {
    uint16  revertNextNCalls; // >0 = force-revert the next N calls' state effects (this one included)
    bool    isStatic;         // dispatch via STATICCALL (read-only; value must be 0)
    uint64  gas;              // EEZ-to-proxy gas budget, including proxy overhead; 0 = uncapped
    address sourceAddress;    // caller identity on the source rollup (used to derive sourceProxy)
    uint64  sourceRollupId;   // caller's rollup ID
    address targetAddress;    // contract to call on this chain
    uint256 value;            // ETH sent
    bytes   data;             // calldata
}
```

L2's `CrossChainCall` (`IEEZL2.sol`) is field-for-field identical; only the struct name differs.

The processor (`_processL2ToL1Calls` on L1 / `_processIncomingCalls` on L2) walks the given call array by a plain local index and, for each non-revert-span call, derives the `sourceProxy` address from `(sourceAddress, sourceRollupId)`, auto-creates the proxy if it doesn't exist, and routes the call through `CrossChainProxy.executeOnBehalf(targetAddress, gas, data){value: value}` (the call's `gas` field caps the whole EEZ-to-proxy call, including proxy overhead and target execution; `0` forwards available gas under EVM rules) — a plain `.call`, or a `staticcall` when `isStatic` (a static call carrying value is malformed and reverts `StaticCallWithValue`). If the destination call itself reverts, the proxy's `.call` returns `(success=false, retData=revertReason)` and that is hashed into `CALL_END` — natural reverts need no special wrapping. Each call's identity (its `crossChainCallHash`, with `targetRollupId` = the executing chain's ID) is folded into `CALL_BEGIN`, so the hash commits to *which* call ran, not just its result. Every call's `sourceRollupId` must be in the entry's proven set (its `rollupUpdates` on L1) — enforced at batch validation (`CallSourceNotVerified`).

### `revertNextNCalls`: forced-revert context

`revertNextNCalls > 0` is the **forced-revert** mechanism: the next `revertNextNCalls` calls (including this one) execute, each succeeding or failing on its own, and have their state effects rolled back at the protocol layer. The rolling hash still commits to the calls' real outcomes (typically `success=true` with the captured `returnData`); state changes and interior logs disappear. Mechanically, the processor slices the span and self-calls `executeInContextAndRevert(span)`. If processing returns normally, it reverts with `ContextResult(rollingHash, reentrantConsumed)` — state rolls back, the rolling hash and reentrant cursor escape via the revert payload and are restored by the outer frame. An earlier validation error can instead abort the span without that transport. Full mechanics: `CORE_PROTOCOL_SPEC.md` §D.4.

`revertNextNCalls` covers a contiguous run of calls within one call array (an entry's top-level array or one reentrant frame's own sub-array). The processor supports nested spans by recursion. The local blob/DSL generator preserves interior nested markers because an inner rollback can affect later calls before the outer rollback. When spans share a start, it keeps the already-rolled-back prefix and marks the remaining outer suffix separately. Exact source boundaries travel in translator sidecar metadata; this describes the local generator, not a production prover guarantee.

#### When `revertNextNCalls` is the right tool

A concrete use is an L2→L1 call whose L1 target succeeds but whose enclosing L2 application frame rolls back. The L1 L2Tx entry uses `revertNextNCalls = 1` to execute that call and discard its state effects. For L1→L2 calls erased by an enclosing L1 revert, the integration instead treats them as lookups and sends no L2 delivery; see [delivery units](#delivery-units-and-execution-transactions).

For natural failures — a destination contract that simply `revert`s — `revertNextNCalls = 0` is correct and simpler:

- The proxy `.call` returns `success=false` with the destination's revert payload as `retData`.
- `CALL_END(false, retData)` is hashed into the rolling hash.
- The destination's own revert rolls back the destination's state.

A naturally reverting target normally needs no extra rollback span. Adding one introduces gas overhead and changes which surrounding effects survive: for example, auto-created source proxies and interior logs are also rolled back. The rolling hashes coincide only when the recorded call identities and outcomes remain the same.

**Reentrant reverted calls take a different path entirely.** When the destination contract called from `_processL2ToL1Calls` on L1 / `_processIncomingCalls` on L2 re-enters EEZ (or EEZL2) via a proxy and the caller try/catches, a revert of that nested call is a `success == false` entry in the unified reentrant table — *not* `revertNextNCalls`: the `try/catch` already provides the isolation boundary, and the row runs the reverted frame with its own sub-hash check (see the Reentrant Table section below). For the full situation → structure decision, see "When to use which structure".

---

## ExpectedL1ToL2Call (L2: `ExpectedOutgoingCrossChainCall`)

```solidity
struct ExpectedL1ToL2Call {
    bytes32      expectedL1toL2Hash;           // position key: keccak256(crossChainCallHash ‖ expectedRollingHash)
    L2ToL1Call[] l2ToL1Calls;                  // the reentrant frame's OWN sub-calls, processed in order (subject to gas checks)
    bytes32      rollingHash;  // L1 checkpoint after callbacks, before NESTED_END; untagged for STATIC
    bool         success;                      // whether the reentrant call returns or reverts
    bytes        returnData;                   // pre-computed return value (revert payload when !success)
}
```

L2's `ExpectedOutgoingCrossChainCall` (`IEEZL2.sol`) is field-for-field identical modulo names (`expectedOutgoingHash`, `incomingCalls`).

One unified table holds **every** reentrant kind — plain SUCCESS, read-only STATIC, and try/catch'd REVERTED (`!success`). Each is content-addressed by a single key:

```solidity
expectedL1toL2Hash = keccak256(abi.encodePacked(crossChainCallHash, expectedRollingHash))
```

where `crossChainCallHash` already folds `isStatic` (a static read keys distinctly from a state-changing call) and the routed rollup, and `expectedRollingHash` is the live `_rollingHash` at the instant the call fires — which binds the recorded calls and nesting boundaries. Local writes or an enclosing revert can leave this hash unchanged, so the key does not identify a unique occurrence.

When a destination contract called by the processor calls back into a proxy (e.g., contract D on L2 calls C's proxy on L2 to reach C on L1), `executeCrossChainCall` detects `_insideExecution() == true` and routes to `_consumeNestedCall`:

1. Compute `expectedL1toL2Hash = keccak256(crossChainCallHash ‖ _rollingHash)`.
2. On either chain, try each matching row in an isolated self-call. Advance the cursor, fold `NESTED_BEGIN`, run the callbacks and compare the resulting hash with the row's `rollingHash`. Any failure (a hash mismatch or another error, such as `InsufficientEntryBalance`) rolls the attempt back. Once a row validates, a successful call folds `NESTED_END` and returns the saved answer. A failed call reverts with the saved payload. The batch proof binds the saved result and the pre-close checkpoint to the same row. The L2 system integration supplies the same checkpoint in each mutable row.
3. No match: fold `CALL_NOT_FOUND(crossChainCallHash)` into `_rollingHash` and return empty bytes. The divergence surfaces as `RollingHashMismatch` at the entry boundary — it is preserved across explicit `revertNextNCalls` transport through `ContextResult`, but an ordinary enclosing revert erases it. An intervening catch does not protect it from a later enclosing revert. Valid proofs must exclude missing-call and insufficient-gas markers from expected entry/sub-hashes. On L1 there is one additional gate before all of this: the reentrant call's target rollup must be in the executing entry's proven set (`ReentrantDestinationNotVerified`).

EEZ and EEZL2 both scan forward from the current cursor. Once a mutable call commits a row at index j, the next scan begins at j + 1 and skips all earlier rows, including previous nonmatches. A reverting consumption restores the old cursor. A reverted candidate with a wrong sub-hash is retried before its cached payload can reach the caller. If every nested candidate misses, the caller receives empty success and the surviving trace contains the miss marker. A validated cached revert can instead be caught by the caller.

A reverted sub-execution reuses the **host table** for its own deeper reentrant calls (Solidity forbids recursive structs); the live `_rollingHash` folded into each key keeps the contexts distinct. STATIC-kind entries in this table are matched only via `staticCrossChainCall` (their `crossChainCallHash` folds `isStatic = true`, so a CALL-keyed scan can never hit them) — see the Static Entries section.

### Reverting reentrant calls are table entries too

A reentrant call that **must revert** (the caller catches it with `try/catch`) is a `success == false` entry in the same table — no separate structure, no `revertNextNCalls` wrapper. Its `l2ToL1Calls[]` are any sub-calls that execute (then roll back) during the attempt, the row's `rollingHash` is the expected `_rollingHash` after `NESTED_BEGIN` plus those sub-call folds, and `returnData` is the revert payload. Because the terminal revert rolls back the cursor bump, the consumed slot is "un-consumed" again — the hash is restored too, so an identical retry can select that same row again even after a local write. EEZ and EEZL2 both try the next eligible row when an attempt fails; see [call-pattern limits](CALL_PATTERN_LIMITS.md).

### Completeness accounting

There are no per-frame call counts and no shared flat array: each frame's array is processed in order (subject to gas checks) by `_processL2ToL1Calls` on L1 / `_processIncomingCalls` on L2, so each frame owns its array; a failed gas preflight can stop that local array, and there is no cursor-vs-length check at the entry boundary. Omitting an expected surviving SUCCESS frame changes the rolling hash by omitting its `NESTED_BEGIN`/`NESTED_END` folds. This does not identify which same-key row supplied a saved answer, and ordinary enclosing reverts erase interior observations. An **unconsumed** table entry is inert — the unified table may legitimately contain STATIC and REVERTED entries that a given run never touches (e.g. inside a rolled-back span), so no table-length check is performed.

---

## Static Entries (`StaticExecutionEntry` top-level / STATIC-kind reentrant entries)

Read-only cross-chain calls (`STATICCALL`s through a proxy) resolve in two homes — structs, match keys, and full resolution mechanics: **`STATIC_ENTRY.md`**:

- **Nested (inside an execution)** — a STATIC-kind row of the unified reentrant table (previous section), keyed by `expectedL1toL2Hash` with `isStatic = true` and `value = 0` folded into the call hash. The key folds the live `_rollingHash`, pinning the read to its recorded hash context, which can recur after local writes or rollback; the scan runs forward from the reentrant cursor without consuming (a `view` frame can't advance it), and a miss reverts immediately: `ExecutionNotFound()` on L1, `EntryNotFound(bytes32 crossChainCallHash, uint64 callGas)` on L2.
- **Top-level (outside any execution)** — a `StaticExecutionEntry` in the pool. L1 matches `proxyEntryHash` + `destinationRollupId` + every live `expectedRoots` pin (full scan, non-matches skipped; transient pool only while a batch is mid-flight); L2 matches `proxyEntryHash` + `expectedEntryIndex == entryIndex`. L2's `StaticExecutionEntryL2` replaces root pins with the expected cursor and drops `destinationRollupId`.

The standard [same-block restriction](CORE_PROTOCOL_SPEC.md#g4-same-block-restriction) applies. Both homes resolve through `_resolveStaticEntry`: run the entry's read-only sub-calls via STATICCALL, folding the **untagged** accumulator (`keccak256(prev, success, retData)` from `bytes32(0)`, always compared — an empty `calls[]` must match hash `0`), skip the candidate on hash mismatch, otherwise return `returnData` — or revert with it when `!success`. Exhausting candidates reports the normal static lookup miss. Referenced source proxies must already be deployed (`StaticCallProxyNotDeployed`).


Local writes between identical reads can require multiple STATIC rows with the same
position key (or multiple top-level rows with the same pins/cursor). Each row carries
its own callback-result hash and cached outcome; mismatches retry without consuming a
row or folding the host hash. A `1 → 2 → 1` callback sequence can therefore select
rows A, B, A. All candidates must remain in the valid lookup window. Keep the three
logical reads inside their original frame; retries do not create extra deliveries.
See [STATIC_ENTRY §4.4](STATIC_ENTRY.md#44-local-writes-between-identical-static-reads)
for the four cases, builder obligations and regression scenarios.

### When to use which structure

| Situation | Use |
|---|---|
| Reentrant cross-chain call that **succeeds** | `success = true` entry in the unified reentrant table |
| Reentrant cross-chain call that **reverts** (caller catches with try/catch) | `success = false` entry in the unified reentrant table |
| Reentrant cross-chain `STATICCALL` (read-only; may return or revert) | STATIC-kind entry in the unified reentrant table (`crossChainCallHash` folds `isStatic = true`; `success` as appropriate) |
| Top-level static read (returning **or** reverting) | Top-level `StaticExecutionEntry` in the pool (`success` as appropriate) |
| Top-level cross-chain call that reverts (state-changing) | `ExecutionEntry` with `success = false` |
| Inner natural revert of a non-reentrant call | Plain call in the frame's array with `revertNextNCalls = 0`; `CALL_END(false, retData)` captures it |
| Successful call(s) whose state must be force-reverted | `revertNextNCalls > 0` on the first call of the span |

**How EEZ picks** (for a reentrant call that reaches EEZ or EEZL2 via a proxy):

1. If the proxy is in a real STATICCALL frame (its `tstore` self-check reverts), the proxy routes to `staticCrossChainCall`, which computes the hash with `isStatic = true` and scans the active entry's unified table (forward from the cursor) for the key — only STATIC-kind entries can match. Miss → L1 `ExecutionNotFound()` / L2 `EntryNotFound(crossChainCallHash, callGas)`.
2. Otherwise (normal CALL frame), the proxy routes to `executeCrossChainCall` → `_consumeNestedCall`, which computes the hash with `isStatic = false` and forward-scans for the key. A match resolves as SUCCESS or REVERTED per its `success` flag; a miss folds `CALL_NOT_FOUND` and returns empty bytes (a surviving marker fails against an honest marker-free expected hash; ordinary enclosing rollback can erase it) — identically on L1 and L2.

---

## State Deltas (L1 only)

`RollupUpdate` exists only in `IEEZ.sol` — the L2 entry struct has no `rollupUpdates` field.

```solidity
struct RollupUpdate {
    uint64  rollupId;       // which rollup's state changes
    uint192 newEtherBalance; // closing L1 ETH balance for this rollup; packs with rollupId into one slot
    bytes32 currentRoot;   // expected pre-root on rollupId — checked against rollups[rid].root
    bytes32 newRoot;       // post-execution root
}
```

`currentRoot` is checked at consumption time against `rollups[delta.rollupId].root` — it is part of the entry-match predicate on the queue path (a stale entry is a non-match, skipped by the forward scan), and re-asserted upfront in `_executeEntry` (`RootMismatch`) for the immediate L2Tx path that doesn't go through matching. Root checks enforce each rollup's state requirements. They do not determine the execution order across different rollup queues or check other L1 contract state. Even after proof acceptance, an entry cannot execute if its required rollup roots do not match.

**On-chain requirements** (all enforced by `_validateBatchStructure`, not left to prover convention):

- Every entry must carry **at least one** `RollupUpdate` (`EntryHasNoRollupUpdates`) — an empty array would leave the entry unpinned from the backstop (and would break `_insideExecution()`, which is backed by the per-entry allowed-rollups array).
- `rollupUpdates` must be **strictly increasing by `rollupId`**, starting above `MAINNET_ROLLUP_ID` (`RollupUpdatesNotStrictlyIncreasing`) — rejects duplicates and a mainnet delta.
- Every delta's rollup must be in the batch's verified set (`RollupNotInBatch`), and `destinationRollupId` must be among the entry's own deltas (`EntryDestinationNotInRollupUpdates`).
- **Proxy protection**: every executed call's `sourceRollupId` (top-level and every reentrant frame's sub-calls) must be ∈ the entry's deltas (`CallSourceNotVerified`, checked at validation); reentrant / static-read **targets** carry no clear-text field at post time, so they're checked at runtime against the same set (`ReentrantDestinationNotVerified`).

A value-bearing top-level lookup runs the entry's normal accounting checks before its cached revert. Its closing balances (`newEtherBalance`) must account for the incoming value and any other net transfers performed during that attempt. For example, if the caller supplies 1 ETH and the entry makes no other transfers, the closing balances must sum to the opening balances plus 1 ETH. The terminal revert then rolls back both the transfer and the provisional root and balance updates.

The `rollupUpdates` attached to an entry must be the entry's true state transition — the proof is what makes them *correct*; the checks above only make them well-formed and pinned.

### Closing balance (`newEtherBalance`)

Before executing calls, L1 initializes a transient spending allowance from the **live opening balances of this entry's `rollupUpdates`**, plus its top-level inbound `msg.value`. Verification elsewhere in the batch does not contribute funds. Each reentrant proxy receipt increases the allowance. Before any outgoing value call, the amount is checked and reserved; exceeding the allowance reverts `InsufficientEntryBalance` before dispatch. Failed calls restore their reservation; a gas-preflight stop occurs before any reservation. Enclosing reverts, including `revertNextNCalls`, roll back allowance changes with the physical transfers; the allowance is not transported through `ContextResult`. It is reset between entries. A budget error escaping a deliberate rollback span is wrapped in `UnexpectedContextRevert`.

This limit protects nonparticipating rollups and excludes unaccounted surplus. It permits liquidity sharing among participants, including proven L2-to-L2 transfers without an intermediate L1 payout. It does not replace the circuit's per-rollup solvency obligation or the aggregate invariant below. Builders must simulate this runtime limit.

`newEtherBalance` is the rollup's absolute L1 balance after the entry:

```
newEtherBalance = opening balance + inbound ETH credited to the rollup − outbound ETH it paid (surviving flows only)
```

The opening balance is the rollup's live `rollups(rid).etherBalance` plus the effects of earlier entries in the same root chain, so the builder must know it when building the entry. Per-rollup solvency, including direct L2-to-L2 transfers, is a circuit obligation ([CORE §A.1 Prover constraints](CORE_PROTOCOL_SPEC.md#prover-constraints)); L1 checks only the aggregate below.

Per-entry on L1, the contract verifies at the end of `_executeEntry`:

```
Σ participating rollups' closing etherBalance == _entryTotalAvailableEther
```

`_entryTotalAvailableEther` is the unsigned transient total described above: top-level inbound value plus participating opening balances and reentrant receipts, less outgoing reservations. Failed dispatch restores its reservation. `_applyRollupUpdates` writes each `newEtherBalance` and returns their sum; a mismatch with the available total reverts `EtherBalanceMismatch`. Algebraically, this enforces `Σ rollupUpdates[i].newEtherBalance == Σ opening balances + accounted inbound ETH − successful outbound ETH`, without a separate net-flow accumulator. Calls inside a `revertNextNCalls` span contribute to neither side of that net-flow equation: the span's revert rolls back their ETH transfers and transient writes together, even though the rolling hash still records their actual success/failure outcomes.

L2 has no per-table ether ledger. `executeCrossChainCall` forwards `msg.value` to `SYSTEM_ADDRESS`; system loads add `msg.value` to pooled funds used by incoming transfers. Replacement retains unused balance, and reverts unwind transfers. Issuance/burn semantics and aggregate inventory across partial consumption/replacement require a node/circuit policy; see [L2 funding and inventory](CORE_PROTOCOL_SPEC.md#l2-funding-and-inventory).

---

### Dispatch shortage and completion

After `CALL_BEGIN`, proxy resolution and payload encoding, both mutable processors run `_hasEnoughCallGas`. A shortage folds tag 6 and returns from the current local array without dispatching this call or later siblings. A parent may continue after a stopped rollback span returns its `ContextResult`. Static-result callbacks instead revert `InsufficientCallGas(uint64 callGas)`. Zero cap bypasses the estimate; nonzero estimates exclude new-account costs, returndata processing and the remainder of the entry. Full-array descriptions below assume no early stop. Valid proofs must exclude tags 5 and 6; accepting mocks are policy-negative probes, not proof-policy validation.

## Rolling Hash

A single `bytes32 rollingHash` per entry covers surviving tagged call observations and explicit rollback spans transported by `ContextResult`. Successful nested saved answers are not folded into `NESTED_END`. The accumulator is **seeded** with the entry's starting context and identity, then updated at tagged events:

```
seed (L1)      _rollingHash = keccak256(statesHash, proxyEntryHash)
               where statesHash = fold over rollupUpdates: keccak256(prev, rollupId_i, currentRoot_i), from bytes32(0)
seed (L2)      _rollingHash = keccak256(bytes32(0), proxyEntryHash)

CALL_BEGIN     (1)   keccak256(prev, 0x01, crossChainCallHash)   // binds WHICH call runs
CALL_END       (2)   keccak256(prev, 0x02, success, returnData)  // binds its observed outcome
NESTED_BEGIN   (3)   keccak256(prev, 0x03, crossChainCallHash)   // reentrant frame opens
NESTED_END     (4)   keccak256(prev, 0x04)                       // reentrant frame closes (SUCCESS only)
CALL_NOT_FOUND (5)   keccak256(prev, 0x05, crossChainCallHash)   // reentrant no-match; diverges the hash so the
                                                                 // surviving marker fails a valid expected hash
CALL_INSUFFICIENT_GAS (6) keccak256(prev, 0x06)                 // after CALL_BEGIN; stop this local array
```

At the entry boundary the accumulator is compared once against `entry.rollingHash` (`RollingHashMismatch` — also catches a `CALL_NOT_FOUND` divergence), plus L1's ether invariant (`EtherBalanceMismatch`); then, if `!entry.success`, the entry reverts with `entry.returnData`. There are no cursor-vs-length checks: each frame's call array is processed in order, subject to gas checks, and the unified reentrant table may contain legitimately-unused entries (see Completeness accounting). Static resolutions use a simpler **untagged** accumulator (`keccak256(prev, success, retData)` from `bytes32(0)`). Full hash-chain semantics — the no-index rationale, worked examples, static disambiguation: `CORE_PROTOCOL_SPEC.md` §E.

---

## Transaction Model

### Per-block structure

Each block may contain repeated setup/execution cycles; there is no once-per-block setup guard:
1. **Setup tx**: `postAndVerifyBatch` (L1) or `loadExecutionTable` (L2) — loads the execution table.
2. **Execution tx(s)**: Calls consume the current generation of entries.

Every accepted L1 verification replaces the participating rollups' mutable/static queues and resets their cursors. Each L2 load replaces both active mapping prefixes, resets their lengths and `entryIndex`, and leaves inactive rows outside those lengths unsearchable. Earlier unused work can disappear within the same block. Builders/system integrations own submission ordering, refresh and generation tracking; a block number alone does not identify a table.

On L1, `postAndVerifyBatch` itself runs the leading L2Tx entries inline and can run user-driven cross-chain calls via the **meta hook** (see below) — those don't need a separate execution tx. On L2, `executeIncomingCrossChainCall` combines setup + execution in one system tx (one such tx per committed top-level inbound call — see [delivery units](#delivery-units-and-execution-transactions) below).

### Immediate / deferred split (L1 `postAndVerifyBatch`)

`postAndVerifyBatch` takes a single `ProofSystemBatchPerVerificationEntries calldata batch` argument (NOT an array). The batch carries `expectedRootPerRollup[]` (optional composer-supplied root assertions), `entries[]`, `staticEntries[]`, `immediateEntryCount`, `immediateStaticEntryCount`, `proofSystems[]` (strictly increasing by address), `rollupIdsWithProofSystems[]` (strictly ascending by `rollupId`, each row carrying a strictly-increasing `proofSystemIndexes[]` into `proofSystems[]` and opaque `bytes32 builderData`), `blobIndices[]`, `callData`, `proofs[]` (one per PS), and `bindMsgSenderInPublicInput` (true folds `msg.sender` into the public input — front-run protection). `immediateEntryCount` / `immediateStaticEntryCount` are UNPROVEN dispatch params — not folded into the public input, so the immediate/persistent split can be re-tuned without re-proving. See `MULTI_PROVER_SPEC.md` for the proof-public-inputs construction.

Flow (numbered as in the code):

0. **Reentry guard** — revert `PostBatchReentry` if `_insideExecution()` or `_transientEntriesLength != 0`.
1. (**1a**) Check every `expectedRootPerRollup` pin against the live root (`ExpectedRootMismatch`), then (**1**) **structural validation** via `_validateBatchStructure(batch)`: PS/rollup sorting + registration, per-rollup PS-index ranges, per-entry `rollupUpdates` rules + `destinationRollupId ∈ deltas` + call-source pinning, per-static-entry pin rules, the immediate-prefix bounds (`ImmediateCountExceedsEntries`, `ImmediateStaticEntryCountExceedsStaticEntries`, `ImmediateCountStrandsLeadingL2Tx`), and L2Tx canonicality (`L2TxEntryNotCanonical` — defensive check, see CORE §A.1).
2. **Fetch vkeys**: `_getVerificationKeysPerRollup` calls each rollup contract via `IRollupContract.checkProofSystemsAndGetVkeys(subset)` (the rollup contract enforces its own threshold and per-PS membership; static callbacks cannot complete state writes).
3. **Verify all proofs atomically**: `_verifyProofSystemBatch` builds `sharedPublicInput` (entry hashes, static-entry hashes, blob hashes, `keccak(callData)`, per-rollup `customData` fetched via `getCustomData(batch.rollupIdsWithProofSystems[r].builderData)`, and the bound sender) plus a per-PS accumulator, and calls `IProofSystem.verify(proofs[k], publicInputsHash[k])` for each PS — false returns revert with `InvalidProof`; verifier reverts propagate their original error. Either unwinds the batch.
4. **Mark verified-this-block** (`_markVerifiedBlockAndResetQueues(rid)`): zeros `entryQueueLength` / `staticEntryQueueIndex` and resets `entryQueueIndex` without deleting mapping entries on **every** verify — a same-block re-verify replaces only entries in that rollup's destination queues (no append). Joint entries stored in other rollups' queues remain eligible under their live-root checks; see the [Settlement Model](CORE_PROTOCOL_SPEC.md#settlement-model). Sets the read gate (`lastVerifiedBlock(rid) == block.number`) for `executeCrossChainCall` / `executeL2Txs(rollupId)`.
5. (**5+6**) **Drain the leading L2Tx run inline, straight from calldata**: while `entries[i].proxyEntryHash == 0` and `i < immediateEntryCount`, self-call `_attemptExecuteImmediateL2Txs(entries[i])`; advance after success or a nonempty caught failure (emitting `L2TxSkipped(i, revertData)`). Empty revert data aborts with `ImmediateL2TxOutOfGas(i)` before emission; any outer revert discards skip logs. The entries are never SSTOREd whole — only each entry's reentrant table is parked transiently for the duration of its run. A non-empty run where nothing succeeded reverts `AllImmediateL2TxsFailed`.
6. (**7**) **Meta hook**: if entries remain in the immediate prefix past the leading L2Tx run, `msg.sender` must have code to receive the hook (revert `MetaEntriesWithoutReceiver` otherwise); copy `entries[i..immediateEntryCount)` into `_transientEntries` and `staticEntries[0..immediateStaticEntryCount)` into `_transientStaticEntries`, incrementing their transient lengths from zero, then call `IMetaCrossChainReceiver(msg.sender).executeMetaCrossChainTransactions()`. The hook can invoke `executeCrossChainCall` / `executeL2Txs(rollupId)` to consume the transient entries (one global cursor, in array order). If no hook fires (empty immediate prefix, or one drained entirely by the L2Tx run) a non-zero `immediateStaticEntryCount` reverts `ImmediateStaticEntriesWithoutImmediateEntries` — the transient static pool is only reachable through the hook, so the declared entries would be silently dropped.
7. (**8**) `_saveRemainderEntries(batch)` (**unconditionally** — even if the meta hook left transient entries unconsumed): push `entries[immediateEntryCount..]` to `verificationByRollup[entry.destinationRollupId].entryQueue` and `staticEntries[immediateStaticEntryCount..]` to the corresponding `staticEntryQueue`. Each entry's `RollupUpdate.currentRoot` is checked at consumption time. A later entry is blocked if a skipped transition leaves a required rollup root unmatched. Dependencies on other L1 state need their own checks.
8. (**9**) **Clear the transient tables** (this also closes the re-entry window), then `emit BatchPosted(sharedPublicInput, rollupIds)`.

A batch with `immediateEntryCount == 0` means no inline execution and no meta-hook consumption — all entries flow straight to per-rollup queues.

### Delivery units and execution transactions

Delivery units differ by direction. An execution entry describes work; several entries can execute within one L1 transaction.

- **L1→L2**: Each committed top-level mutable call consumes one L1 entry and is delivered in its own system-only `executeIncomingCrossChainCall` transaction on L2. That delivery replaces the L2 table and executes `entries[0]`; reentrant work stays within its open frame. Separate top-level calls from the same L1 transaction have separate L2 deliveries. The inbound identity includes `incomingCalls[0].gas`, so it equals the L1 source identity only when that gas field is zero; the circuit/integration must correlate the source occurrence and inbound fields explicitly.
- **L2→L1**: One source L2 transaction is represented by one L1 L2Tx entry (`proxyEntryHash == 0`), whose `l2ToL1Calls[]` may contain several top-level calls. `postAndVerifyBatch` can execute multiple such entries in one L1 transaction; queued entries can be consumed through `executeL2Txs`. On L2, the system loads one table per user transaction (`loadExecutionTable`), right before it, and that transaction consumes it. Sharing a table across transactions is not prevented, but any transaction making a matching call can then consume another's entry, skipped entries are lost, and static entries pinned to `expectedEntryIndex` see a cursor other transactions moved.

For example, two proxy calls in one L2 transaction consume two L2 entries but execute together in one L1 L2Tx entry; see [the two-call fixture](../script/e2e/scenarios/multi_call/L2_to_L1/multi-call-twiceL2/E2EMultiCallTwiceL2.s.sol). Keep reentrant calls within their containing entry/frame rather than splitting them into independent deliveries.

**L1→L2 lookups have no delivery transaction:** a top-level static read, a call that reverts on L2, or a call whose L1 frame is later reverted is resolved from signed return/revert data. Nothing is applied on L2 and its root does not move (CORE §A.1, L2 prover constraints). L2→L1 static or reverting calls instead execute on L1 within their source transaction's L2Tx entry.

---

## Flow Patterns

In the diagrams below, "MAINNET" means rollupId 0 (L1) and "L2" means whichever rollup ID the L2 chain has registered with the `EEZ` registry. `seed` is the per-side entry-begin seed from the Rolling Hash section. Each chain's entry lists only the calls that execute **on that chain**.

Two hash notations appear; they differ only in the `callGas` term:

- `hash(isStatic, src, srcRollup, dest, destRollup, value, data)` — `callGas = 0`. Used for everything on L1, for L2 outgoing keys only in gas-independent mode, and for every flat-call `CALL_BEGIN` fold on both chains. The L2 inbound binding folds `incomingCalls[0].gas` instead.
- `hashL2Out(isStatic, src, srcRollup, dest, destRollup, value, callGas, data)` — explicit `callGas`, marking outgoing keys used by `EEZL2.executeCrossChainCall` and `staticCrossChainCall`: an L2 entry's top-level `proxyEntryHash` and a `expectedOutgoingHash`. The examples assume `incomingCalls[0].gas = 0` and pass outgoing `callGas = 0` (`useGasLeft = false`), where it equals `hash(...)` with the same seven fields; under `useGasLeft = true` the observed gas makes the outgoing key distinct.

### L1→L2 (simple)

Alice on L1 calls a contract B on L2. B's proxy on L1 forwards Alice's call to L1's `EEZ.executeCrossChainCall` (consuming entry [0] — no calls execute on L1, the pre-computed result is returned). The L2 system later delivers the call on L2 via `executeIncomingCrossChainCall`.

**L1 execution table** (`postAndVerifyBatch`):
```
[0] DEFERRED
    proxyEntryHash      = hash(false, src=Alice, srcRollup=MAINNET, dest=B, destRollup=L2, value=v, data=calldata)
    destinationRollupId = L2   // routes into verificationByRollup[L2].entryQueue; must be ∈ rollupUpdates
    l2ToL1Calls         = []   // nothing executes on L1 — B runs on L2
    expectedL1ToL2Calls = []
    rollingHash         = seed(rollupUpdates, proxyEntryHash)   // no calls: the hash is just the seed
    success             = true
    returnData          = <B's return>   // pre-computed by the prover
    rollupUpdates         = [ { rollupId=L2, currentRoot=S0, newRoot=S1, newEtherBalance=B0+v } ]   // B0 = L2's opening balance
```

(An immediate L2Tx entry for the batch's other work can live in the same batch ahead of this one, with `proxyEntryHash == 0`.)

**L2 execution table** (loaded atomically by `executeIncomingCrossChainCall`):
```
[0] proxyEntryHash = hash(false, Alice, MAINNET, B, L2, v, calldata)
    // same hash as the L1 entry — executeIncomingCrossChainCall recomputes it from
    // incomingCalls[0] and reverts EntryHashMismatch on divergence
    incomingCalls = [{ revertNextNCalls=0, isStatic=false, src=Alice, srcRollup=MAINNET,
                       dest=B, value=v, data=calldata }]
    expectedOutgoingCalls = []
    rollingHash = H( seed(proxyEntryHash) → CALL_BEGIN(hash of the B call, targetRollup=L2)
                     → CALL_END(true, <B's return>) )
    success     = true
    returnData  = <B's return>
    // no rollupUpdates / destinationRollupId — the L2 struct has neither field
```

**Execution**:
- **L1**: Alice calls B's proxy → `executeCrossChainCall(Alice, calldata)` → `_consumeAndExecuteEntry` matches entry [0] (identity + routing + live state pins), applies the deltas, verifies the seed-only rolling hash → returns `<B's return>`.
- **L2**: System submits `executeIncomingCrossChainCall(entries, staticEntries)` with `msg.value == v` → atomically replaces the table, checks `entries[0].proxyEntryHash` against the hash of `incomingCalls[0]`, and drives the call processor → B executes on L2 via Alice's proxy.

### L2→L1 (simple)

Alice on L2 (through contract D) calls a contract C on L1.

**L1 execution table** (`postAndVerifyBatch`):
```
[0] IMMEDIATE (L2Tx)   proxyEntryHash = bytes32(0)
    destinationRollupId = L2   // must be ∈ rollupUpdates (MAINNET can never be a delta);
                               // immediate entries inline-execute on L1 regardless of this field
    l2ToL1Calls = [{ revertNextNCalls=0, isStatic=false, src=D, srcRollup=L2,
                     dest=C, value=0, data=calldata }]
    expectedL1ToL2Calls = []
    rollingHash = H( seed(rollupUpdates, 0) → CALL_BEGIN(hash(false, D, L2, C, MAINNET, 0, calldata))
                     → CALL_END(true, <C's return>) )
    success     = true
    returnData  = ""
    rollupUpdates = [ { rollupId=L2, currentRoot=S0, newRoot=S1, newEtherBalance=B0 } ]   // no value moves
```

(Often this is `entries[0]` with `immediateEntryCount = 1`, executed inline by `postAndVerifyBatch`; a non-leading L2Tx entry is queued and consumed via `executeL2Txs(L2)`.)

**L2 execution table** (`loadExecutionTable`):
```
[0] DEFERRED
    // L2-OUTGOING key (callGas = 0 under useGasLeft = false)
    proxyEntryHash = hashL2Out(false, src=D, srcRollup=L2, dest=C, destRollup=MAINNET, 0, callGas=0, calldata)
    incomingCalls = []          // nothing executes on L2 — C runs on L1
    expectedOutgoingCalls = []
    rollingHash = seed(proxyEntryHash)
    success     = true
    returnData  = <C's return>
```

**Execution**:
- **L2**: Alice's L2 tx calls D, D calls C's proxy on L2 → `executeCrossChainCall(D, calldata)` → consumes entry [0] (no calls; seed-only hash) → returns `<C's return>` to D.
- **L1**: `postAndVerifyBatch` runs entry [0] in the immediate L2Tx run (or `executeL2Txs(L2)` consumes it) — the call routes through D's auto-created proxy on L1, executes the real C, and matches the rolling hash.

### L1→L2→L1 (reentrant L2→L1 inside an L1→L2 call)

Alice on L1 calls D's proxy on L1 (D lives on L2). D, while executing on L2, calls C's proxy on L2 (C lives on L1) — and that D→C leg is what executes on L1.

**L1 execution table** (`postAndVerifyBatch`):
```
[0] DEFERRED
    proxyEntryHash      = hash(false, Alice, MAINNET, D, L2, 0, incrementProxy)
    destinationRollupId = L2
    l2ToL1Calls = [{ revertNextNCalls=0, isStatic=false, src=D, srcRollup=L2,
                     dest=C, value=0, data=increment }]   // the D→C leg is all that runs on L1
    expectedL1ToL2Calls = []
    rollingHash = H( seed → CALL_BEGIN(hash(false, D, L2, C, MAINNET, 0, increment))
                     → CALL_END(true, abi.encode(1)) )
    success     = true
    returnData  = <D's return on L2>
    rollupUpdates = [ { rollupId=L2, currentRoot=S0, newRoot=S1, newEtherBalance=B0 } ]   // no value moves
```

**L2 execution table** (loaded atomically by `executeIncomingCrossChainCall`):
```
[0] proxyEntryHash = hash(false, Alice, MAINNET, D, L2, 0, incrementProxy)
    incomingCalls = [{ src=Alice, srcRollup=MAINNET, dest=D, value=0, data=incrementProxy, ... }]
    expectedOutgoingCalls = [ {
        // L2-OUTGOING key (callGas = 0 under useGasLeft = false)
        expectedOutgoingHash = keccak256( hashL2Out(false, D, L2, C, MAINNET, 0, 0, increment)
                                          ‖ fireHash ),
        // fireHash = the L2 _rollingHash right after CALL_BEGIN of the D call — the point the
        // reentrant call fires
        incomingCalls = [],                 // nothing executes on L2 inside this frame
        rollingHash = H(fireHash → NESTED_BEGIN(crossChainCallHash) → ...sub-call folds...),
        success = true,
        returnData = abi.encode(1)          // C's pre-computed return
    } ]
    rollingHash = H( seed → CALL_BEGIN(hash of Alice→D, targetRollup=L2)
                     → NESTED_BEGIN(hash of D→C) → NESTED_END
                     → CALL_END(true, <D's return>) )
    success = true
    returnData = <D's return>
```

**Execution**:
- **L1**: Alice → D's proxy → `executeCrossChainCall(Alice, incrementProxy)` → consumes entry [0]. The processor routes the single call through D's proxy on L1 — the real C executes and returns `abi.encode(1)`. The entry then returns `<D's return>` (pre-computed) to Alice.
- **L2**: System tx → `executeIncomingCrossChainCall(entries, staticEntries)` → drives entry [0]. The real D executes; when D calls C's proxy on L2 → `executeCrossChainCall(D, increment)` → `_insideExecution() == true` → `_consumeNestedCall` matches the frame by `keccak256(crossChainCallHash ‖ _rollingHash)` → runs the frame's (empty) sub-array between `NESTED_BEGIN`/`NESTED_END` → returns `abi.encode(1)` to D.

### L2→L1→L2 (reentrant L1→L2 inside an L2→L1 call)

Alice on L2 calls A's proxy on L2 (A lives on L1). A, while executing on L1, calls B's proxy on L1 (B lives on L2) — the A→B leg executes on L2.

**L1 execution table** (`postAndVerifyBatch`):
```
[0] IMMEDIATE (L2Tx)   proxyEntryHash = bytes32(0)
    destinationRollupId = L2
    l2ToL1Calls = [{ src=Alice, srcRollup=L2, dest=A, value=0, data=callBProxy, ... }]
    expectedL1ToL2Calls = [ {
        expectedL1toL2Hash = keccak256( hash(false, A, MAINNET, B, L2, 0, increment)
                                        ‖ fireHash ),
        // fireHash = the L1 _rollingHash right after CALL_BEGIN of the Alice→A call
        l2ToL1Calls = [],                   // nothing executes on L1 inside this frame
        rollingHash = H(fireHash → NESTED_BEGIN(crossChainCallHash) → ...sub-call folds...),
        success = true,
        returnData = abi.encode(1)          // B's pre-computed return
    } ]
    rollingHash = H( seed → CALL_BEGIN(hash(false, Alice, L2, A, MAINNET, 0, callBProxy))
                     → NESTED_BEGIN(hash of A→B) → NESTED_END
                     → CALL_END(true, <A's return>) )
    success     = true
    returnData  = ""
    rollupUpdates = [ { rollupId=L2, currentRoot=S0, newRoot=S1, newEtherBalance=B0 } ]   // no value moves
```

**L2 execution table** (`loadExecutionTable`):
```
[0] DEFERRED
    // L2-OUTGOING key (callGas = 0 under useGasLeft = false)
    proxyEntryHash = hashL2Out(false, Alice, L2, A, MAINNET, 0, 0, callBProxy)
    incomingCalls = [{ src=A, srcRollup=MAINNET, dest=B, value=0, data=increment, ... }]
                    // the A→B leg is what executes on L2
    expectedOutgoingCalls = []
    rollingHash = H( seed → CALL_BEGIN(hash of A→B, targetRollup=L2) → CALL_END(true, abi.encode(1)) )
    success     = true
    returnData  = <A's return>
```

**Execution**:
- **L2**: Alice's L2 tx → A's proxy → `executeCrossChainCall(Alice, callBProxy)` → consumes entry [0]. The processor runs the A→B call through A's proxy on L2 — the real B executes — then returns `<A's return>` (pre-computed) to Alice.
- **L1**: `postAndVerifyBatch` runs entry [0] in the immediate run (or via `executeL2Txs`). The real A executes via Alice's proxy; when A calls B's proxy on L1 → `executeCrossChainCall(A, increment)` → reentrant → `_consumeNestedCall` matches `expectedL1ToL2Calls[0]` by its position key → returns `abi.encode(1)` to A.

### Forced revert via `revertNextNCalls`

When a chain's prover output marks a cross-chain call as reverted even though the destination call would succeed, the protocol uses `revertNextNCalls` to delineate the contiguous run of calls whose **state effects** must be rolled back. The rolling hash still records the calls' real outcomes (typically `success=true`); only the EVM state changes are discarded.

Example: SCA on L2 calls SCB which makes a successful cross-chain call to Counter on L1, then SCA reverts. From L1's perspective Counter.increment() ran cleanly, but L2's prover output says the higher-level transaction was rolled back, so L1 must not retain the state change.

**L1 execution table** (`postAndVerifyBatch`):
```
[0] IMMEDIATE (L2Tx)   proxyEntryHash = bytes32(0)
    destinationRollupId = L2
    l2ToL1Calls = [
      // The cross-chain call to Counter is wrapped in a revert span of length 1:
      { revertNextNCalls=1, isStatic=false, src=SCB, srcRollup=L2, dest=Counter, value=0, data=increment },
    ]
    expectedL1ToL2Calls = []
    rollingHash = H( seed → CALL_BEGIN(hash of the Counter call) → CALL_END(true, abi.encode(1)) )
    // The hash chain still includes Counter's success — the span rolls back state, not the rolling hash.
    success     = true
    returnData  = ""
    rollupUpdates = [ ... ]   // whatever net delta the prover committed to (the parent tx rolled back on L2)
```

**Mechanism**: when the processor sees `calls[0].revertNextNCalls == 1`, it zeroes the marker in its memory copy, slices the 1-call span, and self-calls `executeInContextAndRevert(span)`, which processes the call (Counter.increment) and then reverts with `ContextResult(rollingHash, reentrantConsumed)`. The revert undoes Counter's effects on L1, but the payload carries the `_rollingHash` computed inside the span back out — so the entry-level hash check still observes Counter's success contribution. `CallsReverted` is emitted and the walk skips past the span.

The self-call boundary provides rollback; `ContextResult` carries the recorded execution hash and cursor back to the enclosing frame.

### Reverting reentrant call (`success = false` frame)

When a reentrant cross-chain call **must revert** (e.g., the destination wraps the call in `try/catch`), it is a `success = false` entry in the same unified reentrant table:

**`entry.expectedL1ToL2Calls`** of the consuming entry:
```
[k] ExpectedL1ToL2Call {
    expectedL1toL2Hash = keccak256( hash(false, D, MAINNET, B, L2, 0, increment) ‖ fireHash ),
        // fireHash = the live _rollingHash at the instant B's proxy is called — this pins the
        // exact execution point, replacing any positional coordinates
    l2ToL1Calls = [],                     // sub-calls that run (then roll back) during the attempt
    rollingHash = H( NESTED_BEGIN(crossChainCallHash) folded onto fireHash
                                     → ...sub-call folds... ),   // tagged schema, checked before reverting
    success = false,
    returnData = <revert payload>,
}
```

When B's proxy is called from inside D's execution (a normal CALL frame), the call routes to `executeCrossChainCall` → `_consumeNestedCall`, which matches the frame by its position key, advances the cursor, folds `NESTED_BEGIN`, runs the frame's own sub-array, checks the sub-hash against the row's `rollingHash`, and reverts with the cached payload. D catches the revert and continues; the terminal revert rolled back the sub-calls' state **and** the cursor bump, so nothing was consumed.

### Same action twice (sequential)

The advancing-cursor explanation below assumes the earlier call commits. If it
reverts, the cursor and nested hash changes roll back. A local write followed by an
identical retry can therefore select the old reverting row again, even when a valid
success alternative exists later. See the [mutable retry tests](../test/EEZExpressiveness.t.sol).

When the same proxy call happens N times in a single transaction (e.g., a contract calling B's proxy twice in a row), each call consumes the next matching entry in the queue. Each entry has the same `proxyEntryHash`; the forward scan from the advancing cursor differentiates them.

```
[0] DEFERRED   proxyEntryHash = hash(B, ...) ... returnData = <first return>
[1] DEFERRED   proxyEntryHash = hash(B, ...) ... returnData = <second return>
```

The destination rollup's `entryQueueIndex` advances from 0 → 1 → 2; the second call lands at `verificationByRollup[B's rollupId].entryQueue[1]`. For *reentrant* repeats inside one entry, a committed earlier frame changes the `expectedRollingHash` component of the next key. Enclosing rollback can restore the earlier hash and cursor, so this distinction does not extend to retries after rollback.

### Sequential entries within a flow

A single user action that performs multiple top-level cross-chain calls produces multiple entries. Each top-level entry-point call consumes one entry. There is no `nextAction` redirection — the user's contract makes each call explicitly, and the table has one entry per top-level call.

For sub-calls **within** a single entry, placement follows the frame structure: calls that execute at the entry's top level live in `entry.l2ToL1Calls[]` (L2: `entry.incomingCalls[]`); calls that execute inside a reentrant frame live in that frame's own `l2ToL1Calls[]` (L2: `incomingCalls[]`) sub-array.

---

## L1 vs L2 Entries

| Aspect | L1 (`EEZ`) | L2 (`EEZL2`) |
|---|---|---|
| **How loaded** | `postAndVerifyBatch(ProofSystemBatchPerVerificationEntries calldata batch)` — single struct (not array) carrying `expectedRootPerRollup[]`, `entries[]`, `staticEntries[]`, `immediateEntryCount`, `immediateStaticEntryCount`, `proofSystems[]`, `rollupIdsWithProofSystems[]`, `blobIndices[]`, `callData`, `proofs[]`, `bindMsgSenderInPublicInput` | `loadExecutionTable(entries, staticEntries)` by `SYSTEM_ADDRESS`; OR `executeIncomingCrossChainCall(...)` for inbound delivery from another rollup (system-only, atomically loads + executes `entries[0]`) |
| **State deltas** | Required: ≥1 per entry, strictly increasing by rollupId, all in batch, `destinationRollupId` ∈ deltas, call sources ∈ deltas (all validation-time); `currentRoot` checked at consumption (match predicate + `RootMismatch` gate); `newEtherBalance` summed in the ether invariant | No `rollupUpdates` field at all — the L2 entry struct omits it (no rollup state on L2) |
| **Matching logic** | Forward-scan from the per-rollup cursor for FULL matches (`_entryMatches`: `proxyEntryHash` + `destinationRollupId == destRid` + every `currentRoot` pin live); non-matches skipped, each match tried until one validates (any failed attempt is undone and the next match tried); every match failed → the last failure is re-raised, no match → `ExecutionNotFound`. Transient branch uses one global cursor with the same predicate | Forward-scan `entries` from `entryIndex` by `proxyEntryHash` alone, same retry; every match failed → the last failure is re-raised, no match → `EntryNotFound(bytes32 crossChainCallHash, uint64 callGas)` |
| **Top-level reverting call** | Normal `ExecutionEntry` with `success = false` — run, verified, then reverted with `returnData` (no fallback pool) | Same |
| **Static entries** | Pool: batch `staticEntries[]` → `_transientStaticEntries` (leading `immediateStaticEntryCount`, scanned exclusively while a batch is mid-flight) / per-rollup `staticEntryQueue`. Match: `proxyEntryHash` + `destinationRollupId` + all `expectedRoots` pins live (full scan). | `staticEntries` pool, matched by `proxyEntryHash` + `expectedEntryIndex == entryIndex` (no roots to pin) |
| **Ether accounting** | Per-entry closing balances equal `_entryTotalAvailableEther` (equivalently `Σ newEtherBalance == opening total + net inbound − successful outbound`) | Pooled system funding pays incoming calls; outgoing call value goes to `SYSTEM_ADDRESS`. No per-table ledger. |
| **Repeated call identity** | Successful consumption advances to the next matching row. A revert restores the cursor, so an identical retry can select the same row. | Same |
| **Immediate/deferred split** | Leading L2Tx run executed straight from calldata; meta-hook remainder in `_transientEntries` / `_transientStaticEntries`; rest published to per-rollup queues **unconditionally** (`currentRoot` checks rollup state; L1 determines settlement order across queues) | No transient tables — all entries go directly to `entries` / `staticEntries` |
| **Meta hook** | `IMetaCrossChainReceiver(msg.sender).executeMetaCrossChainTransactions()` if immediate-prefix entries remain past the leading L2Tx run (codeless sender reverts `MetaEntriesWithoutReceiver`) | Not present |
| **Immediate entry** | Leading `proxyEntryHash == 0` entries run inline during `postAndVerifyBatch` via `_attemptExecuteImmediateL2Txs` (try/catch self-call); a nonempty failure emits `L2TxSkipped` and is skipped; empty revert data aborts with `ImmediateL2TxOutOfGas`; an all-failed non-empty run reverts `AllImmediateL2TxsFailed`, discarding all logs | Not expressible — no consumption path matches `proxyEntryHash == 0` on L2. Inbound work arrives via `executeIncomingCrossChainCall` (non-zero `proxyEntryHash`); locally-initiated work is consumed by the user's own tx through a proxy |
| **`executeL2Txs`** | `executeL2Txs(uint64 rollupId)` — permissionless; consumes the next matching entry on `rollupId`'s queue with `proxyEntryHash == bytes32(0)` | Not present (L2 has no `executeL2Txs` entry point) |
| **Inbound system-only call** | Not present | `executeIncomingCrossChainCall(entries, staticEntries)` — `onlySystemAddress`, payable (`msg.value` adds pooled funding; aggregate node/circuit inventory policy required), atomically replaces the table, requires non-empty `incomingCalls` on `entries[0]`, checks `entries[0].proxyEntryHash` against the hash of `incomingCalls[0]` (`EntryHashMismatch`), consumes `entries[0]` (emitting `IncomingCrossChainCallExecuted` and `ExecutionConsumed(hash, 0)`), returns `entries[0].returnData` |

### Atomicity via Solidity revert

An EVM revert rolls back the affected frame's state, transfers, cursor advances and transient writes. A caller that catches the revert can continue its transaction. `revertNextNCalls` uses a deliberate inner revert to discard a call span's state effects while transporting its hash and reentrant cursor through `ContextResult`. An entry with `success = false` verifies its recorded execution and then reverts with its cached result.

Use Solidity revert for top-level failures (whole-transaction abort). Use `revertNextNCalls` for inner spans whose state must be rolled back while the outer execution continues.

---

## Don'ts

### Never mark a reverting reentrant call `success = true`

A `success = true` reentrant entry commits its frame into the host's continuous rolling hash and returns. A call the destination expects to revert must be a `success = false` entry — `_attemptNestedCall` verifies the checkpoint and the caller then reverts with `returnData`, rolling back the frame's state and cursor bump so the protocol observes "attempted and failed" exactly. Don't wrap it in `revertNextNCalls` either — that mechanism is for forced-reverting *successful* calls in a frame's flat array, not for reentrant frames.

### Never split nested calls into separate transactions

Keep each side's open execution frame in one local transaction. The same leg can be a local call on one chain and an expected outgoing row on the other. For L1→L2→L1, the L1 callback belongs in the L1 entry's `l2ToL1Calls`, while its cached result is a row in L2's `expectedOutgoingCalls`. A further L1→L2 call made by that callback is a row in L1's `expectedL1ToL2Calls`.

Wrong:
```
TX1 on L1: Alice → proxy → executeCrossChainCall (CALL into L2's space)
TX2 on L1: system → executeCrossChainCall (reentrant CALL back from L2)  ← WRONG: separate tx
```

Right:
```
TX1 on L1: Alice → L2 proxy → executeCrossChainCall
  → consumes one entry and executes its local l2ToL1Calls[] callbacks
  → if a callback calls another L2 proxy, resolve expectedL1ToL2Calls[k]
    by keccak256(crossChainCallHash ‖ live rolling hash)
  → that row's own l2ToL1Calls[] run within the same transaction
```

### Never use `executeL2Txs` for L1→L2 flows

`executeL2Txs(rollupId)` exists only on L1 and consumes the next matching entry on that rollup's queue with `proxyEntryHash == 0` — it commits pure L2 transactions (and L2 transactions that touch L1) on L1. For L1→L2 flows, the user's call enters the protocol via `executeCrossChainCall` on the proxy on L1, and the L2 side is delivered by the system via `executeIncomingCrossChainCall`. Don't call `executeL2Txs` to start an L1→L2 flow.

### Never call `executeL2Txs` while inside a cross-chain execution

`executeL2Txs(rollupId)` reverts with `L2TxNotAllowedDuringExecution` if `_insideExecution() == true`. L2Tx entries are top-level only; reentrant calls must use the proxy path.

### Consistent rollupId / sourceRollupId semantics

- `targetRollupId` in every call hash = **target** (where the call executes)
- `sourceRollupId` in every call hash = **origin** (where the caller lives)
- On L1, calls produced by `executeCrossChainCall` have `sourceRollupId = MAINNET (0)` — top-level and reentrant alike.
- On L2, calls produced by `executeCrossChainCall` have `sourceRollupId = ROLLUP_ID` (this L2's ID).
- `isStatic` is part of the hash: a read-only call and an otherwise-identical state-changing call hash differently. Static hashes always carry `value = 0`.
- On L1, every supplied local call's `sourceRollupId` must be in the entry's proven `rollupUpdates` set. L2 has no corresponding proven-rollup set and trusts the system-loaded tables. EEZ and EEZL2 both reject creating a source proxy for their own rollup ID (`SameNetworkProxy`).

### Don't rely on positional grouping across frames

Each call array — the entry's `l2ToL1Calls[]` (L2: `incomingCalls[]`) and every reentrant frame's own sub-array — is processed in array order by its own frame, subject to the gas-shortage early return. The semantic structure (which calls belong to which frame) comes from **where the array lives**, not from counts or a shared cursor. What binds frames to execution points is the `expectedL1toL2Hash` key: the live rolling hash at fire time. The builder must simulate the execution to capture each frame's fire-point hash exactly; a frame keyed at the wrong point simply never matches, and a surviving `CALL_NOT_FOUND` fold fails against an honest expected hash. Ordinary enclosing rollback can erase it.
