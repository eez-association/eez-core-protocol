# Testing and going live

## 1. How to test

Use the real test network, in two steps:

1. **Forge tests on a fork of the test network**, for each contract's own logic and access
   checks. A fork has the real EEZ contracts, so proxy addresses are the real ones. To act as
   a contract on the other chain, impersonate its proxy:

   ```solidity
   vm.prank(eez.computeCrossChainProxyAddress(myContractOnL1, 0));
   receiver.credit(bob, 5); // as if myContractOnL1 called across
   ```

   Example: [assets/test/AuthenticatedReceiver.fork.t.sol](../assets/test/AuthenticatedReceiver.fork.t.sol).

   To run it in your Foundry project: install `forge-std` (`forge install foundry-rs/forge-std`),
   copy this skill's `assets/` folder into your `test/` folder (so `test/assets/...`, keeping
   its layout so the relative imports work), then:

   ```bash
   EEZL2_ADDRESS=<eezL2Address> forge test --fork-url "$EEZ_L2_RPC"
   ```

   Cross-chain calls don't work on a fork, because only the composer can prepare them.

2. **The full flow on the test network**, through the EEZ RPC (sections 3–6). This is the only
   way to test the real cross-chain behavior. Before sending, simulate it with
   `eez_debugQuoteFee` to see every call on both chains.

## 2. EEZ RPC

Use each chain's **EEZ RPC** for everything. Cross-chain transactions work only through it,
because its composer prepares the other chain's side; a plain RPC, such as a public Chiado
one, can't quote or send them.

| | Test network | Mainnet |
| --- | --- | --- |
| `EEZ_L1_RPC` | `https://eez.dev/composer/l1` | `https://rollupx.eez.dev/composer/l1` |
| `EEZ_L2_RPC` | `https://eez.dev/composer/l2` | `https://rollupx.eez.dev/composer/l2` |
| Trace visualizer (for `eez_debugQuoteFee` results) | `https://chiadox.eez.dev/dashboard/#/visualizer?mode=trace` | `https://mainnet.eez.dev/dashboard/#/visualizer?mode=trace` |

Don't hard-code chain IDs: read them from `eez_composerInfo` (`supportedNetworks`) and check
`eth_chainId` on the RPC before signing.

**Send a cross-chain transaction to the EEZ RPC of the chain where it starts**: `EEZ_L1_RPC`
for L1 → L2, `EEZ_L2_RPC` for L2 → L1, with a fee quote from that same RPC.

The EEZ RPC doesn't serve `debug_trace*`. To see the calls of a cross-chain transaction, use
`eez_debugQuoteFee` ([how](eez-rpc.md#2-simulate-before-sending-eez_debugquotefee)).

## 3. Find the EEZ addresses

Call `eez_composerInfo` on `EEZ_L1_RPC` ([how](eez-rpc.md#1-discover-contracts-and-chain-ids)).
It gives the EEZ address on L1, the EEZL2 address on L2 and both chain IDs. Save the EEZL2
address (`eezContracts.eezL2Address`) as `EEZL2_ADDRESS`; the fork test uses it too. Get the
L2's rollup ID from the chain itself:

```bash
cast call "$EEZL2_ADDRESS" 'ROLLUP_ID()(uint64)' --rpc-url "$EEZ_L2_RPC"
```

## 4. Deploy

Deploy your contracts and create the proxies they need with normal transactions. If contracts
on the two chains need each other's addresses, predict them (CREATE2, or the deployer's next
nonce) or set them once after deploying.

One `forge script` can deploy on both chains, one fork per chain:

```solidity
uint256 l1 = vm.createFork(vm.envString("EEZ_L1_RPC"));
uint256 l2 = vm.createFork(vm.envString("EEZ_L2_RPC"));
vm.selectFork(l1); vm.startBroadcast(pk); /* deploy on L1 */                vm.stopBroadcast();
vm.selectFork(l2); vm.startBroadcast(pk); /* deploy on L2, link to L1 */    vm.stopBroadcast();
vm.selectFork(l1); vm.startBroadcast(pk); /* link to L2 */                  vm.stopBroadcast();
```

Run it with `--broadcast --slow`. A contract exists only on the fork it was deployed on: read
its values while that fork is selected.

## 5. Send a cross-chain transaction

1. Simulate it with `eez_debugQuoteFee` and check every call on both chains succeeds.
2. Get a fee quote with `eez_quoteFee` for the exact transaction.
3. Sign with the quoted gas limit and fees, and send it to the same EEZ RPC.

Details, the fields to use and what to do when the quote fails: [eez-rpc.md](eez-rpc.md).

## 6. Check the result

Track it with `eez_getCrossChainTransaction` until `lifecycle` is `terminal`
([how](eez-rpc.md#5-track)). Then confirm the outcome by **reading state on both chains**
(balances, counters, events). The source receipt alone doesn't show that the other chain did
its part. If you don't know whether a send went through, look it up by hash before sending
again.

## Safety

Never print or commit private keys or signed transactions. Ask before sending anything on
mainnet.
