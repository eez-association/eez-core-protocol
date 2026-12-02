# EEZ RPC for dapps

Each chain has one **EEZ RPC** ([endpoints](testing-and-live.md#2-eez-rpc)). It serves the
normal Ethereum methods plus the `eez_*` methods below. The **source chain** is where the user
sends the transaction: use its EEZ RPC for the fee quote, simulation, sending and status.

All examples are plain JSON-RPC over HTTP POST; `curl` is enough. None of them signs or sends
a transaction.

## Methods

All six are read-only.

| Method | Send to | Params | Purpose |
| --- | --- | --- | --- |
| `eez_composerInfo` | `EEZ_L1_RPC` | `[]` | EEZ contract addresses, chain IDs, composer version |
| `eez_quoteFee` | source chain | `[<tx>]` | Gas limit and fees to sign with |
| `eez_debugQuoteFee` | source chain | `[<tx>, {"transactionTypes":["0x2"],"trace":"calls"}]` | Quote + why it failed + simulated calls on both chains |
| `eez_getCrossChainTransaction` | source chain | `["<source tx hash>"]` | Progress, rejection details, related transactions |
| `eez_getSettlementByL2Block` | `EEZ_L2_RPC` | `[{"blockHash":"<L2 block hash>"}]` | The L1 transaction that settled an L2 block |
| `eez_getSettledL2RangesByL1Block` | `EEZ_L1_RPC` | `[{"blockHash":"<L1 block hash>"}]` | The L2 blocks settled through an L1 block |

`<tx>` is `{"from","to","data","value","nonce"}`, with `value` (wei) and `nonce` as hex.
Get the nonce with `eth_getTransactionCount(<sender>, "pending")` on the same EEZ RPC.
Settlement queries take the **receipt's block hash**, not the transaction hash.

## 1. Discover contracts and chain IDs

```bash
curl -sS "$EEZ_L1_RPC" -H 'Content-Type: application/json' \
  --data '{"jsonrpc":"2.0","id":1,"method":"eez_composerInfo","params":[]}'
```

```json
{
  "eezContracts": {
    "eezL2Address": "0x…",            // EEZL2 on L2
    "eezRegistryAddress": "0x…",      // EEZ on L1
    "eezRollupManagerAddress": "0x…"  // the rollup's contract on L1
  },
  "supportedNetworks": { "eezL1": <L1 chain ID>, "eezL2": <L2 chain ID> },
  "version": "0.1.0"
}
```

`supportedNetworks` are Ethereum chain IDs, not EEZ rollup IDs (get the rollup ID with
`EEZL2.ROLLUP_ID()`). In call traces, an L1 frame whose `from` is `eezRegistryAddress` is EEZ
delivering a cross-chain call through a proxy.

## 2. Simulate before sending: `eez_debugQuoteFee`

Use this instead of `debug_traceCall`. It simulates the transaction on **both chains**,
shows every call, and estimates fees. It does not send anything or need a private key.

```bash
curl -sS --max-time 60 "$EEZ_L2_RPC" -H 'Content-Type: application/json' --data '{
  "jsonrpc":"2.0","id":1,"method":"eez_debugQuoteFee",
  "params":[
    {"from":"<sender>","to":"<contract on the starting chain>","data":"<calldata>","value":"0x0","nonce":"<hex nonce>"},
    {"transactionTypes":["0x2"],"trace":"calls"}
  ]}' > debug.json
```

Don't pass `"latest"` or `{"tracer":"callTracer"}` as you would to `debug_traceCall`.

| Where to look | What it tells you |
| --- | --- |
| `error` | The request itself failed. |
| `result.options[0]` | `gas` (gas limit), `maxFeePerGas`, `maxPriorityFeePerGas`, `estimatedFee` (wei) |
| `result.options[0].error` | This fee option failed (e.g. the tx reverts or the sender lacks funds). |
| `result.diagnostics.options[].error.details` | **Why**: `reason`, decoded `message`, raw `revertData`, failing `stage` |
| `result.diagnostics.trace.runs[]` | Simulation runs, each with a `frames[]` list of calls |

**Follow your call** in the **last** run with `purpose: "composition"`; earlier runs are
gas-estimation repeats, not separate transactions:

```bash
jq '[.result.diagnostics.trace.runs[] | select(.purpose=="composition")] | last
    | .frames[] | {id, parentId, chainId, from, to, crossChain,
                   selector: .input.hex[0:10], status}' debug.json
```

`id` / `parentId` link calls, `chainId` is the chain, `status` is success or revert, and
`output.hex` is the returned bytes (decode with the called contract's ABI; `0x` is normal for
functions that return nothing).

**To see it visually**, paste the response's `result` object into the EEZ dashboard's trace
visualizer ([address](testing-and-live.md#2-eez-rpc)).

- A frame's gas includes its nested calls, so don't add gas across frames. For the total, use
  the quote's `gas`.
- Check `trace.truncated`, `trace.omittedRuns`, `trace.omittedFrames`, each run's `complete`
  and each input/output's `truncated` to know whether data is missing.
- A successful simulation does not guarantee the real transaction is accepted. Get a fresh
  `eez_quoteFee` before sending.

## 3. When the quote fails: `unsupported_transaction`

`eez_quoteFee` returns options with an error and no usable quote:

```json
{"options":[
  {"error":{"code":"unsupported_transaction","message":"unsupported quote: gas estimation or final effect validation failed"},"type":"0x0"},
  {"error":{"code":"unsupported_transaction","message":"unsupported quote: gas estimation or final effect validation failed"},"type":"0x2"}]}
```

This is a general code: it is also what you get when the transaction simply **reverts**.
Don't send with guessed fees. Instead:

1. Repeat the same request with `eez_debugQuoteFee` (section 2).
2. Read `result.diagnostics.options[].error.details`:
   - `reason: "execution_reverted"`: the transaction itself reverts. `message` is the decoded
     `Error(string)`, `revertData` the raw bytes (decode custom errors with the target's ABI).
   - `stage` says where it failed (e.g. `gas_estimation`).
3. In the `composition` run, find the **deepest frame with `status: "revert"`**: its `chainId`
   and `to` tell you which contract on which chain reverted.
4. If no frame has `crossChain: true`, the call never left the source chain: check that `to`
   is a deployed contract or proxy there.
5. Check the nonce is the sender's real pending nonce.

**Worked example.** An L2 user calls `changeOwner(address)` on an L2 proxy for an L1 contract.
The quote fails; the debug quote says `message: "Caller is not owner"`, and the trace shows:

| id | parent | chain | from → to | status |
| --- | --- | --- | --- | --- |
| 0 | – | L2 | user → L2 proxy of the L1 contract | revert |
| 1 | 0 | L1 | EEZ → L1 proxy of the user (`crossChain: true`) | revert |
| 2 | 1 | L1 | L1 proxy of the user → the L1 contract, `changeOwner` | **revert "Caller is not owner"** |

Routing worked. On L1 the contract sees `msg.sender` = **the user's proxy on L1**, not the
user's address, and that proxy is not the owner. Fix: call from the real owner, or make the
proxy the owner. Changing fees will not help.

## 4. Send

1. `eez_quoteFee` on the source chain's EEZ RPC with the exact transaction you will sign.
2. Pick the option for your transaction type. If it has an `error`, stop (see section 3).

   | Type | Fields to use |
   | --- | --- |
   | Legacy `0x0` | `gas`, `gasPrice` |
   | EIP-1559 `0x2` | `gas`, `maxFeePerGas`, `maxPriorityFeePerGas` |

   **`gas` is the gas limit** (`gasLimit = BigInt(option.gas)`); no `eth_estimateGas` needed.
   Don't use wallet default fees. The quoted priority fee is far above the chain's base fee:
   the composer raises it so a cross-chain transaction pays at least part of the cost it
   causes (the proof, posting the batch and its calldata on L1, and the gas the composer
   spends). Send it as quoted. `expiresAt` (hex Unix seconds) is a suggested expiry;
   a quote can become unusable sooner. Max cost is `value + gas × maxFeePerGas`.
   `requestHash` identifies the quote, not a transaction.
3. Sign and send through the **same EEZ RPC** (e.g. a wallet configured with it), keeping
   sender, target, calldata, value, nonce and type exactly as quoted.
4. If the send times out, check `eez_getCrossChainTransaction` before resending.

With Foundry, send it with `cast send --async`, one flag per quote field (`--gas-price` is the
max fee for an EIP-1559 transaction). `--async` prints the hash without waiting for a receipt,
which can stay `null` while the composer holds the transaction; track it as in section 5:

```bash
cast send --async <to> <calldata> --gas-limit <gas> --gas-price <maxFeePerGas> \
  --priority-gas-price <maxPriorityFeePerGas> --nonce <quoted nonce> --rpc-url "$EEZ_L2_RPC"
```

Don't send cross-chain transactions with `forge script`: it simulates locally first, where a
call through a proxy fails, and it picks its own gas and fees.

Deployments and ordinary transfers don't need a quote; send them through the EEZ RPC with
normal fees.

## 5. Track

Poll `eez_getCrossChainTransaction` with the source transaction hash **until `lifecycle` is
`terminal`**. Until then, every other field can still change.

| Field | Meaning |
| --- | --- |
| `lifecycle` | `queued` → `in_flight` → `terminal` |
| `ownership.state` / `.reason` | Processing state, and why it ended (e.g. `Committed`, `SimulationFailed`). |
| `ownership.rejection.error` | Why processing stopped, when it was rejected. |
| `ownership.canonical` | The L1 block that includes the result (for L1- and L2-started transactions). |
| `transactions.attemptGeneration` | Which composer attempt the links below belong to. |
| `transactions.complete` | All related transactions of **this attempt** are listed; doesn't mean their calls succeeded. |

Related transactions (each is `{chainId, hash}`, with Ethereum chain IDs):

| Reference | L1 → L2 (started on L1) | L2 → L1 (started on L2) |
| --- | --- | --- |
| `l1` | the user's transaction | the L1 posting transaction |
| `postBatch` | the L1 batch-posting transaction | the same L1 posting transaction |
| `l2[]` | the deliveries on L2 (see below) | the L2 system transaction that loads the table, and the user's transaction |

- `eth_getTransactionByHash` / `eth_getTransactionReceipt` can return `null` while the
  composer is still holding the transaction. "Not found" does not mean rejected: the composer
  status and rejection details are in this response.
- While `lifecycle` is `in_flight`, a new attempt can replace `postBatch` and `l2[]`, so they
  can point to transactions that never land. Read them only once `lifecycle` is `terminal`.
- Once terminal, check the listed receipts and your application's state on both chains.

**Where the L2 side shows up.** In unsigned **type `0x45` system transactions** on L2, listed
in `transactions.l2[]`, not under the user's address:

- **L1-started:** one transaction per committed top-level call to L2, calling
  `EEZL2.executeIncomingCrossChainCall`. Nested callbacks run inside it and get no transaction
  of their own. Static reads, calls that revert on L2 and calls whose L1 frame is rolled back
  deliver nothing, so `l2[]` can be empty.
- **L2-started:** one transaction calling `EEZL2.loadExecutionTable`, immediately before the
  user's transaction in the same L2 block.

Type `0x45` transactions pay no fees: RPC shows `gasPrice` and the signature fields as `0x0`,
and no `maxFeePerGas` / `maxPriorityFeePerGas`.

## What works where

| Request | Result |
| --- | --- |
| `eez_debugQuoteFee` with `trace: "calls"` | Cross-chain simulation with linked frames from both chains. Not a trace of mined transactions. |
| Cross-chain `eth_estimateGas` | Works in both directions. |
| Cross-chain `eth_call` | Fails. Simulate with `eez_debugQuoteFee`, or read state directly on the other chain. |
| `debug_traceCall`, `debug_traceTransaction` | Not served. Use `eez_debugQuoteFee` to see the calls. |
