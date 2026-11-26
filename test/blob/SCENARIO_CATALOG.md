# Scenario Catalog — the L1 batch each shape produces

Companion to [`ScenarioCatalog.t.sol`](./ScenarioCatalog.t.sol). For every basic
cross-chain shape it shows the `ProofSystemBatchPerVerificationEntries` the blob
framework derives and posts on L1 (`EEZ.postAndVerifyBatch`), and who consumes
each entry. All contents below were dumped from the real `TableGenerator` output
for the exact scripts in the test file.

## Legend

| Symbol | Meaning |
|---|---|
| `A`, `B` | rollup ids of L2_A (= 1) and L2_B (= 2); L1 is rollup id 0 |
| `G_A` | L2_A's pre-tx root (`keccak("blobfw-genesis", A)` on a fresh harness) |
| `S1_A` | L2_A's post-tx root |
| `E_A` | L2_A's L1 ether balance before the entry (`TableGenerator.GENESIS_ETHER_BALANCE` on a fresh harness); with no value moved, `newEtherBalance == E_A` |
| `driver_X` | the tx's origin driver actor on chain X (fires the root calls) |
| `target_X` | the call-target actor on chain X |
| `cch(...)` | `computeCrossChainCallHash(isStatic, src, srcRid, dst, dstRid, value, 0, data)` — the destination-kind hash (`callGas = 0`); every hash in the L1 batch uses it |
| `H(...)` | `keccak256(abi.encodePacked(...))` — one fold of the accumulator |
| `h0 … hN` | the rolling hash after each fold, written as an explicit chain: `h0` is the seed — `H(0, rid, currentRoot)` per state pin, closed with `H(pins, proxyEntryHash)`; `f_` marks a reverted frame's discarded branch, `s_` the untagged static accumulator |
| tag bytes | `1` = CALL_BEGIN · `2` = CALL_END · `3` = NESTED_BEGIN · `4` = NESTED_END (· `5` = CALL_NOT_FOUND) |

Wrapper fields identical in every batch the harness posts (omitted below):

```
expectedRootPerRollup = []           // no composer assertions
proofSystems               = [mockPS]     // single proof system
proofs                     = ["proof"]
rollupIdsWithProofSystems  = every rollup the entries' rollupUpdates / statics' pins touch
blobIndices                = []
callData                   = ""
blockNumber                = 0            // no block binding
bindMsgSenderInPublicInput = false
immediateStaticEntryCount  = 0
```

Two recurring entry roles:

- **L2Tx host** (`proxyEntryHash = 0`): the single L1 commitment of an
  L2-origin transaction. Posted as `entries[0]` with `immediateEntryCount = 1`,
  so `postAndVerifyBatch` executes it inline — every call that lands on L1
  during that tx runs inside it.
- **Origin entry** (`proxyEntryHash = cch(root call)`): an L1-origin root call.
  Posted deferred (`immediateEntryCount = 0`) into the destination rollup's
  queue; the L1 driver's proxy call consumes it right after the batch, in the
  same block.

**Test-only root and delivery model.** The generator assigns synthetic roots to
touched rollups, including those whose deliveries fail or are rolled back in
cases 12/13/15. These cases deliberately attempt L2 deliveries to exercise the
contracts' rollback mechanics; the generated roots are not production state roots.

With the current prover, the corresponding failed or subsequently reverted
L1-to-L2 calls are lookups: no L2 delivery occurs and no L2 state or root change
results from those calls. The delivery attempts and root advances described in
cases 12/13/15 belong only to this test harness. They do not describe a conflict
in production protocol semantics.

---

## 1. L2-only transaction

An L2_A transaction with no cross-chain calls (raw messages:
`Initiate(A) · Finish` — the DSL can't express a call-free tx).

```
entries = [{
    rollupUpdates        = [{ rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A }],
    proxyEntryHash      = 0x0,                    // pure L2 tx — the L2Tx host
    destinationRollupId = A,
    l2ToL1Calls         = [],                     // nothing lands on L1
    expectedL1ToL2Calls = [],
    rollingHash         = h0:
        h0 = H( H(0, A, G_A), 0x0 )               // seed only — nothing folds on L1
    success             = true,
    returnData          = "",
}]
staticEntries       = []
immediateEntryCount = 1        // runs inline: just applies the state delta
```

The batch is nothing but the proven state transition of A. On L2_A the tx runs
natively; L1 only advances the root.

## 2. L1 call L2

`L1 call L2_A · L2_A return`

```
entries = [{
    rollupUpdates        = [{ rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A }],
    proxyEntryHash      = cch(false, driver_L1, 0, target_A, A, 0, callData),
    destinationRollupId = A,
    l2ToL1Calls         = [],                     // the call executes on L2_A, not L1
    expectedL1ToL2Calls = [],
    rollingHash         = h0:
        h0 = H( H(0, A, G_A), proxyEntryHash )    // seed only — the call runs on L2_A, not L1
    success             = true,
    returnData          = "dsl.ret#0",            // L2_A's return, pre-computed by the prover
}]
staticEntries       = []
immediateEntryCount = 0        // deferred origin entry
```

The driver's proxy call (`executeCrossChainCall`) scans A's queue, matches
`proxyEntryHash` + the live `currentRoot` pin, applies the delta, and returns
the pre-computed `returnData` — the actual execution already happened on L2_A
and was proven.

## 3. L2 call L1

`L2_A call L1 · L1 return`

```
entries = [{
    rollupUpdates        = [{ rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A }],
    proxyEntryHash      = 0x0,                    // L2Tx host
    destinationRollupId = A,
    l2ToL1Calls         = [{
        revertNextNCalls: 0, isStatic: false, gas: 0,
        sourceAddress: driver_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: callData,
    }],
    expectedL1ToL2Calls = [],
    rollingHash         = h2:
        h0 = H( H(0, A, G_A), 0x0 )               // seed: state pin, then proxyEntryHash
        h1 = H( h0, 1, cch(l2ToL1Calls[0]) )      // 1 = CALL_BEGIN — binds WHICH call ran
        h2 = H( h1, 2, true, "dsl.ret#0" )        // 2 = CALL_END — observed success + retData
    success             = true,
    returnData          = "",
}]
staticEntries       = []
immediateEntryCount = 1        // postAndVerifyBatch runs the L1 call inline
```

The host's `l2ToL1Calls[0]` is the real L1 execution: the manager CALLs
`target_L1` through its proxy, folds the observed result into the rolling hash,
and one final comparison against `entry.rollingHash` proves the prover
committed to exactly this call and result.

## 4. L1 static_call L2

`L1 staticCall L2_A · L2_A return`

```
entries       = []                                // nothing state-changing on L1
staticEntries = [{
    expectedRoots  = [{ rollupId: A, root: G_A }],  // pin, part of the match
    proxyEntryHash      = cch(true, driver_L1, 0, target_A, A, 0, callData),  // isStatic folded
    destinationRollupId = A,
    l2ToL1Calls         = [],
    rollingHash         = 0x0,                    // untagged static accumulator, no sub-calls
    success             = true,
    returnData          = "dsl.ret#0",            // the pre-computed read result
}]
immediateEntryCount = 0
```

A read changes nothing, so there is no `ExecutionEntry` and no root advance —
only a pool `StaticExecutionEntry` pinned to A's **live** root. The driver's
`staticCrossChainCall` requires verification in the current block, matches the
entry by hash + destination rollup + live root pins, and returns the cached result.
Matching pins do not keep the entry usable in later blocks. A root change or a new
batch replacing the queue can also invalidate it within the verification block.

## 5. L2 static_call L1

`L2_A staticCall L1 · L1 return`

```
entries = [{
    rollupUpdates        = [{ rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A }],
    proxyEntryHash      = 0x0,                    // L2Tx host
    destinationRollupId = A,
    l2ToL1Calls         = [{                      // the read REALLY runs on L1
        revertNextNCalls: 0, isStatic: true,      //   dispatched via STATICCALL
        gas: 0, sourceAddress: driver_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: readData,
    }],
    expectedL1ToL2Calls = [],
    rollingHash         = h2:
        h0 = H( H(0, A, G_A), 0x0 )               // seed
        h1 = H( h0, 1, cch_read )                 // 1 = CALL_BEGIN — the STATICCALL row
        h2 = H( h1, 2, true, "dsl.ret#0" )        // 2 = CALL_END — the live L1 read result
    success             = true,
    returnData          = "",
}]
staticEntries       = []
immediateEntryCount = 1
```

A read **of L1** cannot be attested by any rollup proof — L1's state is only
live on L1 — so the L2Tx host carries it as an `isStatic: true` row in
`l2ToL1Calls`, executed via STATICCALL when the host runs inline and folded
into the host's rolling hash: the batch verifies on L1 that the value the
prover cached really is what L1 returns. The L2_A side additionally has the
pool `StaticExecutionEntry` (in A's `loadExecutionTable` table, matched by
hash) that answers the driver's read with the same cached result. Compare
case 4, where the read targets a *proven* L2 and a pinned pool entry alone
suffices.

## 6. L1 call L2 call L1

`L1 call L2_A · L2_A call L1 · L1 return · L2_A return`

```
entries = [{
    rollupUpdates        = [{ rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A }],
    proxyEntryHash      = cch(false, driver_L1, 0, target_A, A, 0, rootData),
    destinationRollupId = A,
    l2ToL1Calls         = [{                      // the callback REALLY runs on L1
        revertNextNCalls: 0, isStatic: false, gas: 0,
        sourceAddress: target_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: cbData,
    }],
    expectedL1ToL2Calls = [],
    rollingHash         = h2:
        h0 = H( H(0, A, G_A), proxyEntryHash )    // seed
        h1 = H( h0, 1, cch_cb )                   // 1 = CALL_BEGIN — the A→L1 callback
        h2 = H( h1, 2, true, "dsl.ret#1" )        // 2 = CALL_END
    success             = true,
    returnData          = "dsl.ret#0",            // the root call's L2_A return
}]
staticEntries       = []
immediateEntryCount = 0        // origin entry, consumed by the driver's proxy call
```

Same origin-entry shape as case 2, but the entry carries the L2_A→L1 callback
in its own `l2ToL1Calls` — consuming the entry executes it live on L1.

## 7. L2 call L1 call L2

`L2_A call L1 · L1 call L2_A · L2_A return · L1 return`

```
entries = [{
    rollupUpdates        = [{ rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A }],
    proxyEntryHash      = 0x0,                    // L2Tx host
    destinationRollupId = A,
    l2ToL1Calls         = [{                      // the root call A→L1
        revertNextNCalls: 0, isStatic: false, gas: 0,
        sourceAddress: driver_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: rootData,
    }],
    expectedL1ToL2Calls = [{                      // unified reentrant table: SUCCESS row
        expectedL1toL2Hash        = H( cch_nested, h1 ),  // position key: fired right after CALL_BEGIN
        l2ToL1Calls               = [],           // the frame has no sub-calls of its own
        rollingHash               = h2,           // checkpoint: after NESTED_BEGIN + sub-calls
        success                   = true,
        returnData                = "dsl.ret#1",  // L2_A's pre-computed callback result
    }],
    rollingHash = h4:
        h0 = H( H(0, A, G_A), 0x0 )               // seed
        h1 = H( h0, 1, cch_root )                 // 1 = CALL_BEGIN — the A→L1 root call
        h2 = H( h1, 3, cch_nested )               // 3 = NESTED_BEGIN — the frame opens
        h3 = H( h2, 4 )                           // 4 = NESTED_END — the frame commits
        h4 = H( h3, 2, true, "dsl.ret#0" )        // 2 = CALL_END
    success             = true,
    returnData          = "",
}]
staticEntries       = []
immediateEntryCount = 1
```

While `target_L1` executes, its call back into L2_A hits the reentrant table:
the key binds `cch_nested` to `h1` — the live rolling hash right after
`CALL_BEGIN(cch_root)` — so the row can only match at that exact execution
point. The frame opens `NESTED_BEGIN`, runs its (empty) sub-array, commits with
`NESTED_END`, and returns the pre-computed data.

## 8. L1 call L2 static_call L1

`L1 call L2_A · L2_A staticCall L1 · L1 return · L2_A return`

```
entries = [{
    rollupUpdates        = [{ rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A }],
    proxyEntryHash      = cch(false, driver_L1, 0, target_A, A, 0, rootData),
    destinationRollupId = A,
    l2ToL1Calls         = [{
        revertNextNCalls: 0, isStatic: true,      // dispatched via STATICCALL on L1
        gas: 0, sourceAddress: target_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: readData,
    }],
    expectedL1ToL2Calls = [],
    rollingHash         = h2:
        h0 = H( H(0, A, G_A), proxyEntryHash )    // seed
        h1 = H( h0, 1, cch_read )                 // 1 = CALL_BEGIN — the STATICCALL row
        h2 = H( h1, 2, true, "dsl.ret#1" )        // 2 = CALL_END — the live L1 read result
    success             = true,
    returnData          = "dsl.ret#0",
}]
staticEntries       = []
immediateEntryCount = 0
```

The read targets L1, so it is a **real** L1 read: an `isStatic: true` row in the
origin entry's `l2ToL1Calls`, executed via STATICCALL when the entry is
consumed (its `cch` folds `isStatic = true`, keying it apart from a mutable
call). It still folds CALL_BEGIN/CALL_END like any sub-call — it runs on L1;
only its state effects are impossible by construction.

## 9. L2 call L1 static_call L2

`L2_A call L1 · L1 staticCall L2_A · L2_A return · L1 return`

```
entries = [{
    rollupUpdates        = [{ rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A }],
    proxyEntryHash      = 0x0,                    // L2Tx host
    destinationRollupId = A,
    l2ToL1Calls         = [{                      // the root call A→L1
        revertNextNCalls: 0, isStatic: false, gas: 0,
        sourceAddress: driver_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: rootData,
    }],
    expectedL1ToL2Calls = [{                      // STATIC row, static-kind key
        expectedL1toL2Hash        = H( cch_read_static, h1 ),  // position key: fired inside the call
        l2ToL1Calls               = [],
        rollingHash               = 0x0,          // untagged accumulator of 0 sub-calls
        success                   = true,
        returnData                = "dsl.ret#1",  // the pre-computed L2_A read result
    }],
    rollingHash = h2:
        h0 = H( H(0, A, G_A), 0x0 )               // seed
        h1 = H( h0, 1, cch_root )                 // 1 = CALL_BEGIN — the A→L1 root call
        h2 = H( h1, 2, true, "dsl.ret#0" )        // 2 = CALL_END — the STATIC row folds NOTHING
    success             = true,
    returnData          = "",
}]
staticEntries       = []
immediateEntryCount = 1
```

The reentrant read of L2_A lives in the same unified table, keyed with the
static-kind hash (`isStatic = true` inside `cch`). `staticCrossChainCall`
resolves it position-pinned but does **not** consume it and folds nothing into
the host hash — compare the `rollingHash` here with case 3: identical shape.

## 10. L1 static_call L2 static_call L1

`L1 staticCall L2_A · L2_A staticCall L1 · L1 return · L2_A return`

The nested read enters **through the static entry**: the pool entry carries
the sub-read in its own sub-call array, re-run live during resolution and
verified by the untagged static rolling hash.

```
entries       = []
staticEntries = [{
    expectedRoots  = [{ rollupId: A, root: G_A }],
    proxyEntryHash      = cch(true, driver_L1, 0, target_A, A, 0, readData),
    destinationRollupId = A,
    l2ToL1Calls         = [{                      // the sub-read of L1, re-run live
        revertNextNCalls: 0, isStatic: true, gas: 0,
        sourceAddress: target_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: innerReadData,
    }],
    rollingHash         = s1:                     // untagged static schema
        s1 = H( 0x0, true, innerResult )          // one fold per sub-read: H(prev, success, retData)
    success             = true,
    returnData          = "dsl.ret#0",            // the outer read's cached result
}]
immediateEntryCount = 0
```

The driver's `staticCrossChainCall` matches the pool entry by hash + pins,
then `_resolveStaticEntry` STATICCALLs the sub-read **for real on L1**
(through the source's proxy via `executeOnBehalf`) and requires the untagged
fold of the observed result to equal `rollingHash` — that is exactly why the
static rolling hash exists. Only then is the cached outer result returned.
The outer read's own execution on L2_A is covered by the root pin.

## 11. L2 static_call L1 static_call L2

`L2_A staticCall L1 · L1 staticCall L2_A · L2_A return · L1 return`

The mirror composes cases 5 and 10: the outer read targets L1, so it runs
live on the L2Tx host (case-5 rule), and while it executes there the actor's
sub-read of A resolves as a STATIC row in the host's reentrant table.

```
entries = [{
    rollupUpdates        = [{ rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A }],
    proxyEntryHash      = 0x0,                    // L2Tx host
    destinationRollupId = A,
    l2ToL1Calls         = [{                      // the outer read, run live on L1
        revertNextNCalls: 0, isStatic: true, gas: 0,
        sourceAddress: driver_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: readData,
    }],
    expectedL1ToL2Calls = [{                      // STATIC row: the sub-read of A
        expectedL1toL2Hash        = H( cch_sub_static, h1 ),  // fired right after CALL_BEGIN
        l2ToL1Calls               = [],
        rollingHash               = 0x0,          // untagged accumulator of 0 sub-calls
        success                   = true,
        returnData                = "dsl.ret#1",  // A's cached sub-read result
    }],
    rollingHash = h2:
        h0 = H( H(0, A, G_A), 0x0 )               // seed
        h1 = H( h0, 1, cch_read )                 // 1 = CALL_BEGIN — the outer read, run live
        h2 = H( h1, 2, true, "dsl.ret#0" )        // 2 = CALL_END — the STATIC row folds nothing
    success             = true,
    returnData          = "",
}]
staticEntries       = []
immediateEntryCount = 1
```

On the L2_A side the pool `StaticExecutionEntry` (loaded via
`loadExecutionTable`, matched by `proxyEntryHash` alone) carries the sub-read
in its `incomingCalls` — re-run live **on A** during the driver's resolution
and checked against the entry's untagged `rollingHash`, just like case 10 on
L1. So the one flow is verified twice, once per chain, each side re-running
the read that lands on it.

## 12. L2a call L1 call/revert L2b

`L2_A call L1 · L1 call L2_B · L2_B returnFail · L1 return`
(L1 calls L2_B, the delivery fails, L1 catches it and commits.)

```
entries = [{
    rollupUpdates = [
        { rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A },
        { rollupId: B, currentRoot: G_B, newRoot: S1_B, newEtherBalance: E_B },  // B advances too!
    ],
    proxyEntryHash      = 0x0,                    // L2Tx host
    destinationRollupId = A,
    l2ToL1Calls         = [{                      // the root call A→L1
        revertNextNCalls: 0, isStatic: false, gas: 0,
        sourceAddress: driver_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: rootData,
    }],
    expectedL1ToL2Calls = [{                      // REVERTED row
        expectedL1toL2Hash        = H( cch_toB, h1 ),  // position key: fired inside the root call
        l2ToL1Calls               = [],           // the failing frame's own sub-calls
        rollingHash               = f1,           // checkpoint: the expected frame hash (see branch below)
        success                   = false,
        returnData                = "dsl.fail#1", // the revert payload L1 catches
    }],
    rollingHash = h2:
        h0 = H( H( H(0, A, G_A), B, G_B ), 0x0 )  // seed: BOTH pins, then proxyEntryHash
        h1 = H( h0, 1, cch_root )                 // 1 = CALL_BEGIN — the A→L1 root call
        ├─ f1 = H( h1, 3, cch_toB )               // 3 = NESTED_BEGIN — the frame that REVERTS:
        │       f1 is checked == the row's rollingHash, then the revert DISCARDS the branch
        h2 = H( h1, 2, true, "dsl.ret#0" )        // 2 = CALL_END — chains from h1, not f1
    success             = true,
    returnData          = "",
}]
staticEntries       = []
immediateEntryCount = 1
```

The `success = false` row runs as a mini-entry: fold `NESTED_BEGIN`, run the
(empty) sub-array, check the live hash against the row's `rollingHash`,
then revert with `returnData`. The revert rolls the host's hash and cursor
back to the fire point, so the final `rollingHash` looks as if the frame never
happened — the row itself is the only proof it did. Note B still appears in
`rollupUpdates` with an advanced synthetic root under the test-only model above.
The current prover does not deliver this failed call to B.

## 13. L2a call L1 ×3, revert the last two

`L2_A call L1 · snapshot · L2_A call L1 (→ nested L1 call L2_B) · L2_A call L1 · revert`
(Three root calls into L1; a Snapshot…Revert region forces the last two —
including the nested B hop — to roll back after executing.)

```
entries = [{
    rollupUpdates = [
        { rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A },
        { rollupId: B, currentRoot: G_B, newRoot: S1_B, newEtherBalance: E_B },
    ],
    proxyEntryHash      = 0x0,                    // L2Tx host
    destinationRollupId = A,
    l2ToL1Calls = [
        {                                         // call 1 — survives
            revertNextNCalls: 0, isStatic: false, gas: 0,
            sourceAddress: driver_A, sourceRollupId: A,
            targetAddress: target_L1, value: 0, data: call1Data,
        },
        {                                         // call 2 — opens the span: itself + call 3
            revertNextNCalls: 2, isStatic: false, gas: 0,
            sourceAddress: driver_A, sourceRollupId: A,
            targetAddress: target_L1, value: 0, data: call2Data,
        },
        {                                         // call 3 — rolled back with call 2
            revertNextNCalls: 0, isStatic: false, gas: 0,
            sourceAddress: driver_A, sourceRollupId: A,
            targetAddress: target_L1, value: 0, data: call3Data,
        },
    ],
    expectedL1ToL2Calls = [{                      // the nested L1→L2_B hop inside call 2
        expectedL1toL2Hash        = H( cch_toB, h3 ),  // position key: fired inside call 2's span
        l2ToL1Calls               = [],
        rollingHash               = h4,           // checkpoint: after NESTED_BEGIN + sub-calls
        success                   = true,
        returnData                = "dsl.ret#2",
    }],
    rollingHash = h8:
        h0 = H( H( H(0, A, G_A), B, G_B ), 0x0 )  // seed: both pins, then proxyEntryHash
        h1 = H( h0, 1, cch_c1 )                   // CALL_BEGIN call 1
        h2 = H( h1, 2, true, r1 )                 // CALL_END
        h3 = H( h2, 1, cch_c2 )                   // CALL_BEGIN call 2 (revertNextNCalls = 2)
        h4 = H( h3, 3, cch_toB )                  // NESTED_BEGIN — the L1→L2_B frame
        h5 = H( h4, 4 )                           // NESTED_END — frame committed
        h6 = H( h5, 2, true, r2 )                 // CALL_END call 2
        h7 = H( h6, 1, cch_c3 )                   // CALL_BEGIN call 3
        h8 = H( h7, 2, true, r3 )                 // CALL_END — every fold SURVIVES the span revert
    success             = true,
    returnData          = "",
}]
staticEntries       = []
immediateEntryCount = 1
```

`revertNextNCalls = 2` on call 2 makes the manager slice calls 2–3 and run them
inside `executeInContextAndRevert`: they execute fully (results verified, hash
folded), then the protocol-level revert rolls their EVM state back while the
rolling hash and cursors escape via the `ContextResult` payload. That is why
the final `rollingHash` still covers every call, and why B's delivery — driven
with its own `revertNextNCalls` on the L2_B side — advances B's root without
leaving committed state.

## 14. Nested L1 call L2a call L1 call L2b call L1

`L1 call L2_A · L2_A call L1 · L1 call L2_B · L2_B call L1 · returns all the way up`

```
entries = [{
    rollupUpdates = [
        { rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A },
        { rollupId: B, currentRoot: G_B, newRoot: S1_B, newEtherBalance: E_B },
    ],
    proxyEntryHash      = cch(false, driver_L1, 0, target_A, A, 0, rootData),  // origin entry
    destinationRollupId = A,
    l2ToL1Calls         = [{                      // the A→L1 callback
        revertNextNCalls: 0, isStatic: false, gas: 0,
        sourceAddress: target_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: cbAData,
    }],
    expectedL1ToL2Calls = [{                      // the L1→L2_B frame, fired inside that callback
        expectedL1toL2Hash        = H( cch_toB, h1 ),  // position key: fired inside the callback
        l2ToL1Calls               = [{            // the frame's OWN sub-call: the B→L1 landing
            revertNextNCalls: 0, isStatic: false, gas: 0,
            sourceAddress: target_B, sourceRollupId: B,
            targetAddress: target_L1, value: 0, data: cbBData,
        }],
        rollingHash               = h4,           // checkpoint: after NESTED_BEGIN + the B→L1 sub-call
        success                   = true,
        returnData                = "dsl.ret#2",  // L2_B's pre-computed return
    }],
    rollingHash = h6:
        h0 = H( H( H(0, A, G_A), B, G_B ), proxyEntryHash )  // seed
        h1 = H( h0, 1, cch_AtoL1 )                // CALL_BEGIN — the A→L1 callback
        h2 = H( h1, 3, cch_toB )                  // NESTED_BEGIN — the L1→L2_B frame
        h3 = H( h2, 1, cch_BtoL1 )                // CALL_BEGIN — the frame's own B→L1 sub-call
        h4 = H( h3, 2, true, retB )               // CALL_END — inside the frame
        h5 = H( h4, 4 )                           // NESTED_END — frame committed
        h6 = H( h5, 2, true, retA )               // CALL_END — the callback's own result
    success             = true,
    returnData          = "dsl.ret#0",            // the root call's L2_A return
}]
staticEntries       = []
immediateEntryCount = 0        // origin entry, consumed by the L1 driver
```

The full recursion collapses into one entry: the top-level callback rides
`l2ToL1Calls`, the L2_B round-trip is a reentrant row, and that row's **own**
`l2ToL1Calls` carries the deepest L1 landing. The single rolling hash chains
every begin/end boundary, so order, count and nesting of all five hops are
verified with one comparison.

## 15. L2a call L1 call L2b, the whole thing reverted on L2a

`snapshot · L2_A call L1 · L1 call L2_B · L2_B return · L1 return · revert`
(One root call, its nested B hop, both returning normally — then L2_A rolls
the span back. The minimal `revertNextNCalls` shape: span = 1.)

```
entries = [{
    rollupUpdates = [
        { rollupId: A, currentRoot: G_A, newRoot: S1_A, newEtherBalance: E_A },
        { rollupId: B, currentRoot: G_B, newRoot: S1_B, newEtherBalance: E_B },
    ],
    proxyEntryHash      = 0x0,                    // L2Tx host
    destinationRollupId = A,
    l2ToL1Calls         = [{                      // the root call A→L1, alone in the span
        revertNextNCalls: 1, isStatic: false, gas: 0,   // 1 = itself only
        sourceAddress: driver_A, sourceRollupId: A,
        targetAddress: target_L1, value: 0, data: rootData,
    }],
    expectedL1ToL2Calls = [{                      // SUCCESS row: the L1→L2_B hop inside the span
        expectedL1toL2Hash        = H( cch_toB, h1 ),  // position key: fired right after CALL_BEGIN
        l2ToL1Calls               = [],
        rollingHash               = h2,           // checkpoint: after NESTED_BEGIN + sub-calls
        success                   = true,         // the hop SUCCEEDS — the span revert is separate
        returnData                = "dsl.ret#1",
    }],
    rollingHash = h4:
        h0 = H( H( H(0, A, G_A), B, G_B ), 0x0 )  // seed: both pins, then proxyEntryHash
        h1 = H( h0, 1, cch_root )                 // CALL_BEGIN — the A→L1 root call
        h2 = H( h1, 3, cch_toB )                  // NESTED_BEGIN — the L1→L2_B frame
        h3 = H( h2, 4 )                           // NESTED_END — frame committed
        h4 = H( h3, 2, true, "dsl.ret#0" )        // CALL_END — every fold SURVIVES the span revert
    success             = true,
    returnData          = "",
}]
staticEntries       = []
immediateEntryCount = 1
```

Compare with case 12, the other way a nested frame can end. There the frame
itself fails: `success = false`, the branch `f1` is checked and **discarded**,
and the final hash chains from `h1` as if the frame never ran. Here the frame
succeeds and commits — `NESTED_BEGIN`/`NESTED_END` stay in the chain — and what
gets undone is the enclosing *call span*, at the protocol layer rather than the
hash layer: `revertNextNCalls = 1` makes the manager run call 1 inside
`executeInContextAndRevert`, so the EVM state rolls back while the rolling hash
and cursors escape through the `ContextResult` payload. Two orthogonal axes:
`success` decides what the *hash* records, `revertNextNCalls` decides what the
*state* keeps.

It is also case 13 stripped to its core — one call in the span instead of a
surviving call plus a two-call region — which isolates exactly what the span
mechanism does. Both A and B still receive advanced synthetic roots in this harness, while
`target_L1` and `target_B` end with `execCount == 0`. In the current prover's
production flow, the rolled-back L1-to-B call causes no B delivery or B root change.
