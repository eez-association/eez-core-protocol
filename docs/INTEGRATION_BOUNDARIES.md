# Integration boundaries

What the node, builder, prover and deployment must handle themselves. These are obligations and current limits, not claims that the off-chain side is implemented. `src/periphery/` (Bridge and friends) is test-only and outside the audit scope.

## Builder and prover

### Proof inputs

- **Per-rollup custom data.** `builderData` is a field of each `RollupIdWithProofSystems` row, so every participating rollup supplies its own value. EEZ passes it to that rollup's `getCustomData(bytes32)` and commits only the returned bytes, keyed by rollup ID. The reference rollup contract reads it as a uint64 L1 block selector. Update batch encoders, rollup contracts and proof-input generation together.
- **Chain configuration is not committed.** The reference custom data carries only L1 block context. Bind the rollup's chain configuration (chain ID, system contracts, genesis, …) either in the verification key or by returning it from a custom rollup contract's `getCustomData`. The rollup ID is already bound.
- **Forbidden markers.** Valid expected hashes never contain `CALL_NOT_FOUND` or `CALL_INSUFFICIENT_GAS`. The contracts only compare hashes, so they cannot see these markers inside one; the proof must exclude them. Tests use mock proof systems that accept everything, so they show runtime behavior, not what a real proof accepts. An ordinary revert erases these markers; `ContextResult` carries the hash across a deliberate rollback span.

### Call hashes and gas

- **Gas budget per call.** A call's `gas` is the whole budget gives the call into the proxy. It pays for the proxy's execution as well as the target call. Zero means no cap. When simulating, cover both hops (EEZ to proxy, proxy to target): memory and return-data costs, cold or warm accounts, and the stipend added when ETH is sent. EEZ's pre-call gas check is only an estimate: passing it does not guarantee the target gets the full cap or completes.
- **Which `callGas` goes into a hash.** With `USE_GAS_LEFT` enabled on L2, calls leaving the L2 (and L2 static reads) fold the observed `gasleft()` into their hash instead of `0`, so the same call can hash differently depending on where the hash is computed. L1 always uses `0`, rolling-hash `CALL_BEGIN` folds always use `0`, and, whatever `USE_GAS_LEFT` is set to, L2 checks an incoming call using that call's own `gas`. See the [call-identity table in Core §C](CORE_PROTOCOL_SPEC.md#c-action-hash-computation).

### L1 ETH

- **How much an entry can spend.** The opening balances of the entry's rollups, plus ETH received during the entry. Outgoing value is subtracted before the call (nested calls and calls that later revert included) and added back if the call fails. An entry cannot spend other rollups' ETH or ETH that EEZ holds outside any rollup balance (e.g. force-sent). Rollups within one entry share the budget: each rollup's balance is not checked separately. L2 funding is covered [below](#l2-funding-and-inventory).

### Building tables

#### L1 and L2

- **Ambiguous static reads.** A static read picks its row by its lookup key and by the results of the row's callbacks, which are run and checked. If two reads need different answers but match on both, the first row answers both; reject or restructure such tables. Two things do tell reads apart:
  - On L2, top-level static rows also match `expectedEntryIndex == entryIndex`. Consuming entry `j` moves the cursor to `j + 1`; a failed consumption rolls it back, static reads never move it, and a new table load resets it to zero.
  - A row whose callbacks return something different is skipped, so local state changes between two reads can select different rows under the same key.

  Answers that differ without any difference in callback results still collide, and with `USE_GAS_LEFT` the observed gas does not make a key unique per state. See [the characterized limits](CALL_PATTERN_LIMITS.md).
- **Nested answers are only checked by the proof.** A successful nested call's `returnData` is not hashed, so only the proof guarantees each row's answer is right for its callback results. Two rows with identical inputs but different answers make the table invalid.
- **Keeping tables up to date is the node's job.** When state changes make a table's saved results wrong, the node must load a new one. Things to model:
  - Rows behind the cursor can never be used again; adding rows needs a new load.
  - A new L1 verification replaces the participating rollups' queues, and a new L2 load replaces both tables and resets the cursor.
  - Within a block, a table may be partly consumed, retried or replaced. A table stays usable across transactions as long as its results are still correct, but a contract's own writes can change state between two static reads in the same transaction.
  - Old rows stay in storage and getters still return them; only rows below `entriesLength` / `staticEntriesLength` are active.
  - A valid proof does not guarantee that every queued or immediate entry will actually be executed.
- **Size limits belong to the composer, poster and node.** They must set maximum batch and array sizes, nesting depth, scan budgets, return-data limits and delivery obligations, and reject work outside them. The gas check is an estimate, not a resource bound.
- **Edge case: retries cost extra gas.** When several rows match the same call (same call hash and, on L1, the same roots), EEZ tries them in order until one validates. Every rejected row is paid for: its work is undone but its gas is spent, and its callbacks run again afterwards. Roughly, a rejected row costs about 32k gas at the top level and 16k nested on L1 (31k and 9k on L2), plus about 20–27k per callback; skipping a non-matching row costs about 2.4k. So a budget that fits any single row can still fail if a wrong row is tried first. A top-level attempt that runs out of gas stops the search, but running out deeper inside it moves on to the next row, so the caller's gas can change which row runs (see [Caveats](CAVEATS.md#gas)). If no nested row validates, the entry fails its final hash check. Tables without duplicate matches never pay this cost.

#### L1

- **Ordering between queued L2 transactions goes in the roots.** If transaction A fails, a later B still runs whenever its starting roots match, and the cursor moves past A. If B must run only after A, set B's `currentRoot` to A's `newRoot`.
- **Alternatives for the same call let caller gas change the result.** If several entries are candidates for the same call (same `crossChainCallHash` and the same live roots), running out of gas deep inside one attempt moves on to the next match, so the caller's gas can change which one runs ([Caveats](CAVEATS.md#gas)). When a later candidate succeeds,  the cursor moves past the earlier ones that failed, so they can never run. Every alternative must match the live state roots, so  root dependencies still constrain the order.

#### L2

- **Check each L2 transaction against the simulation.** The contract only checks that the entry that ran matches its own `rollingHash`, not that it is the entry the system planned. After each transaction, the system must confirm from `ExecutionConsumed` / `EntryExecuted` that the expected entries were consumed with the expected rolling hashes, and treat any difference as a failed execution.
- **Never load alternatives for the same call.** If several entries are candidates for the same call (same `crossChainCallHash`), running out of gas deep inside one attempt moves on to the next match, so the caller's gas can change which one runs ([Caveats](CAVEATS.md#gas)). The system loads one table per transaction, with exactly one entry for each call the transaction makes, in order (a later call with the same `crossChainCallHash` gets its own next entry). If a different entry runs anyway, the check against the simulation (first bullet in this list) catches it.

## L2 funding and inventory

EEZL2 holds pooled ETH. Loading a table adds its `msg.value`; replacing the table keeps the balance and does not assign funds to rows. For example, two 1 ETH loads with only one successful 1 ETH incoming transfer leave 1 ETH in the contract. Reverted transfers and failed inbound deliveries unwind through EVM rollback.

The node and circuit must define the opening balance, new funding, incoming payouts, transfers to `SYSTEM_ADDRESS`, other balance changes and the closing balance, and decide what happens to leftover funds from unused, skipped or replaced work. The contract enforces no per-load balance check. This policy is not yet specified or tested, and this document does not define it.

## Deployment and proof domains

- **Proxy addresses.** Proxies are deployed with CREATE2 by EEZ (or EEZL2) from the `EEZCrossChainBeaconProxy` creation code pinned in `EEZCrossChainBeaconProxyBytecode`. Upgrading their shared implementation (`CrossChainProxy.sol`) does not move proxy addresses; changing the pinned bytes does. A new implementation can change the proxies' gas use, and so the gas folded into hashes when `USE_GAS_LEFT` is enabled. Keep addresses stable across upgrades, since balances, approvals and authentication depend on them.
- **Initialization.** Reference Rollup sets its owner, threshold and keys in `initialize`; its constructor sets the immutable EEZ address and disables initializing the implementation. The ECDSA verifier sets its owner and signer in its constructor. Immutables can work behind delegatecall; check each concrete deployment.
- **Proof domain.** Proof public inputs do not bind the chain ID, registry or protocol version, so separating deployments and freshness rules are external obligations.