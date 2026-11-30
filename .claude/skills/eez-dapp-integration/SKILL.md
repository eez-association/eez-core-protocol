---
name: eez-dapp-integration
description: Integrate a dapp with EEZ synchronous cross-chain calls between Ethereum L1 and EEZ rollups. Use when writing, testing or reviewing contracts that call another chain through a CrossChainProxy, receive calls from another chain, read remote state, move ETH or tokens across chains, or run callback-based DeFi flows (round trips, cross-chain flash loans), and when simulating, sending or debugging those transactions through an EEZ composer RPC.
allowed-tools: Read, Write, Edit, Bash, Grep, Glob
---

# Integrate a dapp with EEZ

EEZ lets a contract call a contract on another chain (L1 ↔ L2) and get the result back in
the same transaction. This skill is self-contained. EEZ is early-stage and unaudited, so check
the deployed version with `eez_composerInfo` before relying on a detail.

## How it works

Your contract calls the remote contract's **proxy on your own chain**, with the remote
contract's normal ABI. The result comes back right away:

```solidity
// on L1: call Counter, which lives on L2
ICounter counter = ICounter(eez.getOrCreateCrossChainProxy(counterOnL2, l2RollupId));
uint256 value = counter.increment(); // runs on L2, returns here in the same transaction
```

On L2 the call really runs, and `Counter` sees `msg.sender` = **your contract's proxy on L2**,
not your contract's address and not the user. That is how a contract checks who called it
from another chain:

```solidity
// on L2: accept calls only from myContract on L1 (rollup ID 0)
require(msg.sender == eez.computeCrossChainProxyAddress(myContractOnL1, 0), "unauthorized");
```

The remote contract can call back into your chain while your call is still running; that is
how round trips such as cross-chain flash loans work.

Each chain has one **EEZ RPC**, used for everything: reads, deploys, ordinary transactions and
cross-chain transactions. A cross-chain transaction goes to the EEZ RPC of the chain where it
starts, with a fee quote from that same RPC.

## Which file to read

| You want to… | Read |
| --- | --- |
| Write a contract that calls or is called from another chain | [patterns.md](rules/patterns.md), then [proxies-and-identity.md](rules/proxies-and-identity.md) |
| Review an app | the checklist below, then [app-caveats.md](rules/app-caveats.md) |
| Test it | [testing-and-live.md](rules/testing-and-live.md) |
| Simulate or send a transaction, or find why a quote failed | [eez-rpc.md](rules/eez-rpc.md) |

Full example contracts are in [assets/examples/](assets/examples/), and a minimal interface in
[assets/IEEZ.sol](assets/IEEZ.sol).

## Checklist before shipping

- [ ] A proxy stands for an address **and** a rollup ID: check both are the ones you mean.
- [ ] A call to a proxy that doesn't exist does nothing. Deploy every proxy you **call** first.
      The proxy that **makes** the call on the other chain is created automatically, except
      for callbacks made during a cross-chain static call: deploy the calling-back contract's
      proxy beforehand.
- [ ] Anyone can call your functions. Every function meant for a contract on another chain
      checks that `msg.sender` is that contract's proxy, for the right address **and** rollup ID.
- [ ] On the other chain `msg.sender` is a proxy, never the original caller's own address. To
      find the original caller (a wallet or a contract), see
      [find the original caller](rules/patterns.md#5-find-the-original-caller).
- [ ] On the receiving chain `tx.origin` is a system or posting account, not the user. Don't
      use it to identify anyone.
- [ ] On another chain your contract acts through its proxy. Prefer using the proxy to carry
      calls and keeping value at an address you control on that chain; value held at the
      proxy can only be moved by cross-chain calls ([options](rules/proxies-and-identity.md#whose-address-holds-what)).
- [ ] A cross-chain call can call back into your contract before it returns, like a
      flash-loan callback. Design for that reentrancy.
- [ ] `.transfer()` / `.send()` to a proxy always fail, and ETH sent to an undeployed proxy
      address never arrives. Use `call{value: …}` to deployed proxies; receivers need
      `receive()`.
- [ ] `eth_call` through a proxy doesn't work. To see what a cross-chain call returns, simulate
      it with `eez_debugQuoteFee` ([how](rules/eez-rpc.md#2-simulate-before-sending-eez_debugquotefee));
      to read state, use the other chain's RPC.
- [ ] A source receipt doesn't show the other chain did its part. Confirm live results by
      reading state on both chains.

## Safety

Never print or commit private keys, RPC URLs containing credentials, or signed transactions.
Ask before sending any live transaction, and always before mainnet.
