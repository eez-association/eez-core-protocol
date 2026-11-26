# Blob ⇄ Table Testing Framework

Proves that the [standardized blob message format](https://github.com/eez-association/eez-core-protocol/blob/567768cd975aacfb4d1f31a1612a185a2280ceb2/docs/blobs/BLOB_FORMAT_SPEC.md)
(version `00`) and this repo's execution tables are two faithful encodings of the same
cross-chain execution: given a set of messages, the framework derives every chain's tables,
derives the messages back from those tables, and **executes the derived tables on the real
`EEZ` / `EEZL2` managers**.

## Test-only delivery and root model

The framework uses synthetic roots and scripted actors to exercise contract
mechanics. In particular, scenario catalog cases 12, 13, and 15 attempt failed or
rolled-back L2 deliveries and advance synthetic roots for touched rollups.
With the current prover, the corresponding failed or subsequently reverted
L1-to-L2 calls are lookups: no L2 delivery occurs and no L2 state or root change
results from those calls. These harness scenarios test rollback behavior; they do
not establish production delivery or root-transition behavior. See the
[scenario catalog's model note](../../test/blob/SCENARIO_CATALOG.md#legend).

## The pipeline

A scenario is written as a blob message list — nothing else. `runScenario` then checks:

```
                 1. codec round trip
  BlobMessage[] ──encode──▶ bytes ──4844 pack──▶ blobs ──unpack+decode──▶ BlobMessage[]  ═ input

                 2. IR round trip
  BlobMessage[] ──parse──▶ ScenarioStore (call forest) ──emit──▶ BlobMessage[]           ═ input

                 3. callGas probe
  ScenarioStore ──probe calls vs empty tables──▶ per-node callGas oracle (gasByNode)
                                                 (all 0 when useGasLeft = false)

                 4. Blob → Table          5. Table → Blob
  ScenarioStore ──TableGenerator──▶ tables ──TableStitcher(+sidecar)──▶ BlobMessage[]    ═ input
                                                                        (canonical input)

                 6. Live execution
  tables ──▶ postAndVerifyBatch / loadExecutionTable / executeIncomingCrossChainCall
         ──▶ scripted actors make the real proxy calls
         ──▶ every return value, revert payload, rollback, ether delta and final
             root asserted
```

## Files

Framework core (this folder, `script/blob/`):

| File | Role |
|---|---|
| `BlobMessages.sol` | Message model + `Msg` builders (`initiate`, `call`, `returnSuccess`, …) |
| `BlobCodec.sol` | Wire codec (LE scalars, protobuf varints, version byte) + §5 validity (bracket discipline via the context stack, placement, padding, close marker) |
| `BlobPacking.sol` | §4 EIP-4844 packing: 31 stream bytes per field element, LSB-first |
| `ScenarioStore.sol` | The IR — a stored call forest; messages→IR parser and IR→messages emitter |
| `TableGenerator.sol` | **Blob → Table**: walks the forest once and builds the L1 batch entries (L2Tx hosts, origin entries, static pool, state-delta ledger, ether invariant) and each L2's units (origin groups / inbound deliveries), simulating every chain's rolling hash exactly |
| `TableStitcher.sol` | **Table → Blob**: rebuilds the forest from tables + sidecar, matching reentrant rows by their content-addressed keys against a re-simulated live hash, and cross-checking every stored `rollingHash` |
| `TableChecks.sol` | Checks for conflicting answers in both directions (blob → table and table → blob). For mutable L2 origin calls, the generator and stitcher check from the live cursor while walking the transaction. Committed calls advance past the selected row, while rollback makes earlier rows eligible again. |
| `ScriptedActor.sol` | Programmable stand-in for application contracts; performs the real nested proxy calls and asserts returns in-flight. An invocation runs the first queued program for its calldata whose steps match; static answers are keyed by the actor's running program step, so a read can answer differently at different steps |
| `BlobTranslator.sol` | One-call facade: blob ⇄ byte stream ⇄ tables (each direction a single function — see below) |
| `BlobConstants.sol` | Shared scalar vocabulary: unit kinds, root kinds, actor step kinds, sentinels, `MAX_CALL_DEPTH`, `blobGenesisRoot` |
| `BlobSidecar.sol` | The sidecar's data model (per-tx metadata, static call fields, sub-read results, chain ops) — shared by stitcher, translator, and harness |
| `CallShapes.sol` | Conversion library between the three call representations: IR (`CallNode`/`CallParams`) ⇄ L1 table rows (`L2ToL1Call`) ⇄ L2 table rows (`CrossChainCall`) |
| `BlobTools.s.sol` + `examples/` | File-based tools: DSL file → tables + wire bytes, blob hex → tables (see below) |

Tests (`test/blob/`):

| File | Role |
|---|---|
| `BlobScenarioBase.sol` | Test harness: chain/actor setup, the 6-step pipeline, per-tx batch posting, unit driving |
| `ScenarioDSL.sol` | The DSL compiler (`DslScenarioBase`): script → messages, auto chain/actor setup, auto `execCount` asserts |
| `DslExamples.t.sol` | Commented walkthrough examples — the place to START reading |
| `ScenarioCatalog.t.sol` + `SCENARIO_CATALOG.md` | The direction catalog: one test per basic cross-chain shape; the MD documents the exact L1 batch each shape produces, and the test pins that shape with assertions |
| `DslScenarios.t.sol` | End-to-end scenarios authored in the DSL (several mirror `BlobScenarios` raw-message twins) |
| `BlobScenarios.t.sol` | End-to-end scenarios authored as raw message lists (shapes the DSL can't express: chain ops, callData tail, custom payloads) |
| `DslParser.t.sol` | DSL rejection tests — every parse error with its exact `DSL line <n>: <reason>` message |
| `BlobCodec.t.sol` | Byte-layer unit tests (round trips + one test per §5 rejection) |
| `BlobTranslator.t.sol` | Facade round trips: blob → data → tables → data → blob, byte-identical for canonical fixtures |

## One-call conversions: `BlobTranslator`

`BlobTranslator.sol` is a facade over the pipeline — each direction is a single call,
no store/generator/stitcher orchestration at the call site:

| Call | Conversion |
|---|---|
| `blobsToData(blobs)` | EIP-4844 blobs → logical byte stream (§4 unpack; padding included, the codec skips it) |
| `dataToBlobs(blobData)` | byte stream (blob portion) → full-size blobs (§4 pack) |
| `dataToTables(blobData, callDataTail)` | byte stream → `Tables` (decode → parse → generate) |
| `dataFromTables(tables)` | `Tables` → byte stream + callData tail (stitch → emit → encode; canonical encoding) |
| `blobsToTables` / `blobsFromTables` | the two composed end to end |
| `messagesToTables` / `messagesFromTables` | same directions at the `BlobMessage[]` level |

`Tables` bundles the L1 batch artifacts, every L2 chain's units in execution order, and
the sidecar — so `dataToTables` output feeds `dataFromTables` directly and round-trips to
the exact bytes for canonical input with the same blob padding. Accepted noncanonical encodings can re-encode differently while preserving the decoded messages. The Solidity codec requires a blob portion, including the version and close marker. Tables are derived with a zero callGas oracle (correct while
deployments run `useGasLeft = false`; the observed-gas mode needs the harness's probe
phase instead). Round-trip tests: `test/blob/BlobTranslator.t.sol`.

## Files in, tables out: `BlobTools.s.sol`

Scenarios can live in `.dsl` files (see `examples/showcase.dsl`) and be turned into
tables from the command line:

```bash
# DSL file → messages, wire bytes, and every chain's tables
forge script script/blob/BlobTools.s.sol --sig "run(string)" script/blob/examples/showcase.dsl

# blob-portion hex file (0x…, padding optional) → messages and tables
forge script script/blob/BlobTools.s.sol --sig "runBlob(string)" my-blob.hex
```

Needs `fs_permissions` read access (set in `foundry.toml`).

## Writing a new scenario

```solidity
contract MyScenario is BlobScenarioBase {
    function setUp() public {
        _setUpChains(2);                        // registers L2 chains 1..2 (chain 0 = L1)
        driver = newActor(0);                   // a tx's root calls share one driver actor
        target = newActor(1);                   //   on the origin chain
    }

    function test_myFlow() public {
        MsgList memory l = Msg.list(8);
        Msg.push(l, Msg.initiate(0, "tx-data"));                                    // origin chain
        Msg.push(l, Msg.call(1, address(driver), address(target), 0, hex"aabb"));   // L1 → chain 1
        Msg.push(l, Msg.returnSuccess("hello"));                                    // its result
        Msg.push(l, Msg.finish());
        Msg.push(l, Msg.closeBlobStream());
        runScenario(Msg.done(l));               // codec + both translations + live execution

        assertEq(target.execCount(), 1);        // committed mutable executions survive;
    }                                           // rolled-back ones (regions, failures) don't
}
```

Rules the harness enforces:
- every `fromAddress` / `toAddress` must be a `newActor(chainId)` on the right chain;
  a call's `fromAddress` must be the actor executing it (the parent's `toAddress`,
  or the tx's driver for root calls);
- chain ids are rollup ids: `0` = L1, L2s are `1..n` in `_setUpChains(n)` order.

Covered message shapes: nested calls across L1/L2A/L2B in every direction, callbacks into
the origin (reentrant tables on both sides), sibling repeats, `ReturnFail` at top level
(entry runs → verifies → reverts) and nested (caught, `success = false` row),
`StaticCall` reentrant (STATIC row) and top-level (pool entry with root pins,
optionally carrying its own live-verified sub-reads),
`Snapshot`/`Revert` (destination-side `revertNextNCalls`, protocol-level rollback observed
via `execCount`), value transfer (L1 ether-delta invariant + L2 mint), `ChainOperation`s
and multi-transaction slots with a callData tail.

## Authoring scenarios as pseudo-code (the DSL)

For generic flows there is a second authoring layer: `DslScenarioBase`
(`test/blob/ScenarioDSL.sol`) compiles a pseudo-code script into the message
list, auto-deploys the referenced chains plus one driver and one target actor
per chain, runs the full `runScenario` pipeline, and asserts every actor's
committed `execCount` against what the script implies:

```solidity
contract MyScenarios is DslScenarioBase {          // no setUp needed
    function test_callback() public {
        runDsl(string.concat(
            "L1 call L2_A\n",
            "L2_A staticCall L1\n",
            "L1 return\n",
            "L2_A call L1        # callback into the origin\n",
            "L1 return\n",
            "L2_A return\n"
        ));
    }
}
```

Grammar (case-insensitive; `#` starts a comment; blank lines ignored):

| Line | Meaning |
|---|---|
| `<chain> call <chain> [value <amount> [wei\|gwei\|ether]]` | executor calls target; opens a frame (optionally carrying ether — default unit wei) |
| `<chain> staticCall <chain>` | read-only frame; nested static calls may target any other chain |
| `[<chain>] return` / `[<chain>] returnFail` | closes the innermost frame |
| `[<chain>] snapshot` … `[<chain>] revert` | forced-revert region in the current frame |
| `--` | transaction separator |

`<chain>` is `L1` or `L2_a`..`L2_z` (chain id 0, 1..26). The leading chain token
is the chain **executing** the instruction and is validated against the context
stack — any structural mistake reverts with `DSL line <n>: <reason>`. On
`return`/`returnFail`/`snapshot`/`revert` it is deducible and may be omitted. The
first instruction of each transaction must name its chain — it fixes the origin
(implicit Initiate); `--` and
end-of-script emit Finish, and end-of-script adds CloseBlobStream. All payloads
are auto-generated and globally unique (`dsl.tx#i`, `dsl.call#k`, `dsl.ret#k`,
…), so repeated shapes never re-match a rolled-back entry. `dslCompile(script)`
returns the compiled `BlobMessage[]` without executing, for message-level
assertions.

DSL limits (in addition to the structural rules below): no
`ChainOperation`s, and one `runDsl` per test (a second run would diverge from a
fresh generator's genesis-derived roots). Scenarios live in
`test/blob/DslScenarios.t.sol`; parser rejection tests in
`test/blob/DslParser.t.sol`.

## Static calls, failures and nested rollback regions

The DSL and table pipeline support:

- Arbitrarily nested static callbacks within the configured depth/resource limits,
  both under top-level reads and reentrant static reads.
- Static reads through third chains, including callbacks returning to an earlier chain.
- Successful mutable child calls followed by a parent `returnFail`; all affected
  application state is rolled back at the appropriate chain/frame boundary.
- Nested `snapshot` / `revert` regions, including regions that start at the same
  call, share an endpoint, or nest inside a call on another chain.
- Mixtures of the above with value transfers and static calls. The local harness
  supplies a conservative system funding budget for L2 callbacks, including work
  that later reverts; this does not specify production mint/inventory policy.

For example, a successful child rolled back by its parent:

```text
L1 call L2_A
  L2_A call L2_B
  return
returnFail
```

And a reentrant static read can itself call back:

```text
L1 call L2_A
  L2_A staticCall L1
    L1 staticCall L2_A
    return
  return
return
```

These shapes run through codec round-trip, IR round-trip, table generation,
reverse decoding, and live execution on the local EEZ managers. `DslShapes.t.sol`
adds mixed cases and bounded fuzz coverage.

## Sidecar metadata and table validation

`TableStitcher` receives tables and sidecar metadata, never the original messages.
The sidecar carries transaction boundaries, static call fields and child counts,
static outcomes, explicit rollback boundaries, chain operations, stream position,
and source gas observations. Full static trees need this metadata because some
read-only legs have no executing destination or independently stored lookup row.

Where a static outcome also appears in a source row, the stitcher compares them.
Callback identities and results are checked against callback arrays and their
untagged hashes; executing destinations are checked against tagged hashes.
Mutable fields/results continue to come from the tables. After reconstruction,
canonical rollback spans are regenerated and compared with every table marker,
so changing region metadata or dropping a required rollback cannot pass silently.

The translator's `Tables.sidecar` ABI: `SidecarStatic` includes `childCount`, static
outcomes are ordered for every static node in DFS order, and `regions` records exact
nested boundaries. Saved table/sidecar bundles must match this ABI.

## Remaining structural and runtime limits

A call must target another chain, static descendants must remain static and carry
no value, and rollback regions must be nonempty and close within their frame.
`CloseBlobStream` remains between transactions. The DSL permits snapshots in mutable
frames; it does not model local storage assignments or arbitrary application code.
Payloads are generated uniquely, so these generic call-tree tests do not reproduce
same-calldata retry aliasing by themselves.

Supporting a shape in the DSL does not remove the runtime limits documented in
[CALL_PATTERN_LIMITS.md](../../docs/CALL_PATTERN_LIMITS.md): gas-sensitive static
outcomes may lack a discriminator, and candidate retries require sufficient gas. The
four static-local-write E2Es are not yet run in staged/parallel network testing and
are excluded from automatic `all` runs.
