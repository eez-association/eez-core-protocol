# TODO

## Follow-up reviews

- [ ] **If EEZ is redeployed on mainnet, use the newer cross-chain proxy.** Compile
      `CrossChainProxy.sol` without a metadata hash (`bytecode_hash = "none"`) and replace the
      provider’s pinned proxy creation code with that build.
      Consider wrapping destination reverts in `ExecutionReverted(revertData)` so EEZ and EEZL2
      can recover the original revert data and handle forwarding failures separately.
      The current gas check mitigates gas starvation when the prover binds a nonzero destination
      gas cap to the user’s authorized gas budget.

## Gas

- [ ] **Meta-hook entries through the transient serializer instead of storage.** `_transientEntries` /
      `_transientStaticEntries` go to storage and back within one tx. Extend
      `ExpectedL1ToL2CallTransient` to whole entries and update the execution/static lookup
      sites. Evaluate L2 `executeIncomingCrossChainCall` separately: later entries and
      static rows must remain available to follow-up transactions in the load block,
      so an entirely transient replacement would change current behavior.
      Benchmark the savings per meta-hook batch against inline execution.

- [ ] **Copy only matching rows for nested L1 calls.** Independent of (and complementary to) the
      meta-hook change above. Update nested CALL and STATICCALL to read the table length once and
      scan keys in place for immediate, meta-hook and persistent entries. Pass the row index to each CALL attempt
      so it reads the matching row once. Preserve the cursor, retries, rollback and empty-table behavior.
      Keep the ABI, proofs and storage layout unchanged. Estimated saving: about 238 bytes of EEZ
      runtime code. Measure bytecode, and benchmark copying and gas as lookup count and table size grow.

- [ ] **Budget L2-to-L1 calls and return-data processing.** Measure total per-entry
      gas and memory: call count, calldata, proxy creation/forwarding, nested callbacks,
      and copying/hashing returned values or revert messages. Include candidate attempts
      when measuring execution costs and cover the corresponding L2 incoming-call paths.
      Define supported size/gas budgets; any limits must agree with proof/execution rules.
      No fixed on-chain limits are selected. Event-log measurements are tracked separately below.

## Benchmarks

- [ ] **Benchmark execution log payloads (L1/L2).** Events carry full return data; L2 also logs the
      whole loaded table. Measure payload size and gas for the current event interface.

## Bytecode

EEZ runtime is 22,776 B of the 24,576 B EIP-170 limit (1,800 B headroom); EEZL2 runtime is
13,062 B. EEZ creation bytecode is 25,176 B before constructor arguments, below the 49,152 B
initcode limit. The compiler is tuned for size (`optimizer_runs = 1`, via-IR), so savings need
config or source changes.

The dominant cost is ABI machinery for the nested batch calldata struct: decoding, per-entry
`abi.encode` hashing, and full struct copies into storage / transient tables. Measure per-region
sizes before estimating a saving; regions share helpers, so their deltas overlap.

- [ ] **Drop CBOR metadata — measure the savings.** In `foundry.toml` `[profile.default]`:
      `bytecode_hash = "none"`, `cbor_metadata = false`. Explorers lose the embedded IPFS source
      hash; verification by compiler settings still works. Dropping the trailer from the proxy
      creation code changes its initcode hash and therefore every CREATE2 proxy address;
      existing deployments must keep their pinned proxy initcode.

- [ ] **Move batch validation + proof verification to an external library — estimated 3.5–4 KB.**
      `_validateBatchStructure`, `_verifyProofSystemBatch`, `_getVerificationKeysPerRollup` are
      self-contained `view` logic over the calldata batch (`rollups` passes as a storage pointer).
      Cost: one extra deployment plus a DELEGATECALL per post. Use when the two above are not enough.
