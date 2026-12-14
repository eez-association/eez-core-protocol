# Caveats

Current contract behavior that applications, builders and operators must plan around.
Call patterns the tables cannot express are listed in [call-pattern limits](CALL_PATTERN_LIMITS.md).
"EEZ" means the EEZ contract on L1 and `EEZL2` on L2.

## Calling through cross-chain proxies

- **Some opcodes see the proxy, not the remote contract.** `BALANCE`, `EXTCODESIZE`, `EXTCODECOPY` and `EXTCODEHASH` read the local proxy account. A `DELEGATECALL` to a proxy runs the proxy's own code in the caller's context; it does not run the remote contract and does not go through EEZ. Block values (`block.number`, `blockhash`, `chainid`, `coinbase`, …) come from the chain the code is running on, so the same action can see different values on L1 and L2.

- **Sending ETH to a proxy with `.transfer()` or `.send()` fails.** Every call to a proxy, including a plain ETH transfer, is handled as a cross-chain call, which needs far more than the 2,300 gas these functions forward. For example, WETH9's `withdraw` pays the caller with `.transfer()`, so withdrawing WETH through a proxy reverts.

- **A proxy calling itself with `staticCheck()`** runs the proxy's internal static-context check instead of making a cross-chain call.

- **ETH sent to a proxy address before deployment is recovered at most once.** On deployment the proxy tries once, with at most 100k gas, to send that ETH to the recovery address. A failure is ignored so it cannot block deployment, and the ETH then stays in the proxy permanently.

## Reading proxy call results

- **A revert does not say whether the entry or the actual cross-chain call failed.** A caller sees the same thing in two cases: EEZ fails to find or validate an entry, or it finds one whose proven result is that the destination reverted. In both cases the proxy reverts, possibly with identical bytes. Applications may legitimately return these same errors, so they are not banned; applications must not infer which case happened. For nested static calls, a failed lookup can produce the same revert bytes as the proven remote revert. If those bytes propagate unchanged and all other checks pass, the enclosing entry can commit even when the application never catches the revert.

- **A proxy out-of-gas can look like a call with an empty revert.** EEZ sees only the proxy's result, so a proxy that runs out of gas and a destination that reverts with no data are both recorded as "failed, no data". An entry expecting success rejects either; one expecting "failed, no data" cannot tell them apart. A nonzero `gas` cap mitigates this risk by limiting the caller’s influence over the [proxy budget](#gas). The proxy can still run out of gas copying return data. A cap too small for the proxy's own work is a composer error.

- **Error markers are undone by reverts.** When a nested call finds no matching entry, or there is not enough gas to dispatch a call, EEZ records a marker in the rolling hash that makes the entry fail its final check. Like any state change, the marker is undone when the local call around it reverts; only forced-revert spans (`revertNextNCalls`) carry it out. So when code around a nested call reverts, the entry cannot tell whether that revert was expected or caused by a protocol error. In particular, a nested call with no matching entry returns success with empty data: never treat that result as approval if it comes out of a reverted `try/catch` probe. Applies on L1 and L2; static reads are not affected, because a missing static entry reverts immediately.

## Gas

- **The pre-call gas check is an estimate.** For a call with a nonzero `gas` cap, EEZ first checks that roughly the cap plus proxy overhead is left. If not, it stops the current list of calls and records an "insufficient gas" marker; valid proofs never contain it, so the entry fails unless an ordinary revert erases the marker. Static reads revert with `InsufficientCallGas` instead. The estimate ignores account-creation costs, copying return data and the rest of the entry, so passing it does not guarantee the call or the entry completes. The cap covers the whole EEZ-to-proxy call: the destination gets less after proxy overhead and the EVM's 63/64 rule (plus a 2,300-gas stipend when ETH is sent), and a cap can be too small even for the proxy. Posters must still supply gas for the whole batch.

- **With `gas == 0`, the caller's gas might change the outcome.** There is no check and the proxy gets whatever gas is left. A destination that runs out records "failed, no data", so the gas the caller sends can change which saved outcome validates. Use a nonzero cap when the outcome must not depend on the caller's gas.

- **Caller gas can change which matching entry runs, even with nonzero caps.** When several entries match the same call, EEZ tries them in order. Running out of gas in the attempt itself stops the search, but running out deeper inside it (a failed gas check, a nested call or a `revertNextNCalls` span) just moves on to the next match. On L1, entries still run in the right order and none is skipped, because each one must match the live state roots. On L2 this must never happen: the system loads one table per transaction and must not include such alternatives.

- **Gas-dependent results and retry cost.** Results that depend only on `gasleft()` cannot always be encoded ([call-pattern limits](CALL_PATTERN_LIMITS.md#gas-sensitive-answers)), and trying stale rows first spends gas that the correct row may then lack ([retry budgeting](INTEGRATION_BOUNDARIES.md#builder-and-prover)).

## Delivery

L1 ordering of deferred entries is defined in the [Settlement Model](CORE_PROTOCOL_SPEC.md#settlement-model).

- **Inside the meta hook, cross-rollup calls only reach rollups verified in the same batch.** A rollup verified by an earlier batch in the same block is unreachable (`ExecutionNotFound`). Call it after `postAndVerifyBatch` returns, or verify both rollups together.

- **The composer decides what is delivered.** It can withhold a batch or, if it controls the posting contract, leave optional entries unexecuted; proving the execution settings would not force that work either. Applications that need particular entries to run must enforce it themselves. Without `bindMsgSenderInPublicInput`, another poster can submit the batch with different immediate counts and an empty meta hook, discarding deferred entries. Sender binding limits who can post but does not force execution.

- **An old proof can still replace queued work.** Every accepted batch replaces the participating rollups' queues and marks them verified in this block, which blocks `setRoot` for the rest of the block. An old proof that still verifies can therefore discard useful queued entries or trigger that block even when its own entries cannot run against the current roots. Root checks stop stale state changes, not these side effects. Rollups that need freshness can enforce it in their own verification context.

## ETH accounting

- **Within one entry, participating rollups share ETH.** Outgoing ETH is limited by the combined balance of the rollups in the entry plus ETH received so far, not by each rollup's own balance, so one rollup can temporarily spend another's ETH. On-chain, only the total of the closing balances (`newEtherBalance`) is checked at the end, and a mismatch reverts the entry. Each rollup's circuit must reject the entry if any participant's running balance goes below zero. Rollups outside the entry and untracked ETH cannot be spent. This is the same settle-at-the-end pattern as Uniswap v4's `PoolManager`.

- **L2 ETH is one pool across table loads.** Loading a new table does not reset leftover ETH, and nothing on-chain checks that a load is balanced. Partial use, reverts and leftovers need an explicit node/circuit accounting policy; see [L2 funding and inventory](CORE_PROTOCOL_SPEC.md#l2-funding-and-inventory).

## Deployment

- **Separate deployments must not accept each other's proofs.** Public inputs do not include the chain id, the registry address or a protocol version. Each rollup is verified on its designated L1, and independent deployments must use distinct verification setups; reusing the same rollup/proof configuration across them is unsupported.
