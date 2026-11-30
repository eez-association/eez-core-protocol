# Caveats for apps

Read [patterns.md](patterns.md) first. These are the ways a cross-chain call differs from a
normal call, and what to do about each.

## Calling the other chain

- **Check the contract and the network.** As on Ethereum you can call the wrong contract, but
  now you can also call the right address on the wrong network. A proxy stands for an
  *(address, rollup ID)* pair, so check both:
  - A wrong address is an empty account on the other chain: calls "succeed" and do nothing.
  - A wrong rollup ID reaches a different rollup. Anyone can register a rollup with its own
    proof system, and a rollup's answers are only as trustworthy as that proof system and its
    operator. A malicious rollup can return whatever its prover attests.

  Only integrate with rollups you trust, take their IDs and contract addresses from your
  config (checked against `eez_composerInfo`), and check both when accepting calls.
- **A missing proxy fails silently.** A call to an address with no code does nothing and
  doesn't revert. Deploy the proxy before calling it.
- **The other chain never sees the original caller's own address as `msg.sender`.** It sees
  the caller's proxy: the user's proxy if the user called directly, your contract's proxy if
  the user went through your contract. See
  [find the original caller](patterns.md#5-find-the-original-caller).
- **`tx.origin` is the user only on the chain where the transaction started.**

  | Code running… | `tx.origin` |
  | --- | --- |
  | on the starting chain, including callbacks into it | the user |
  | on L2, for a transaction that started on L1 | the L2 system account that delivers the call (`EEZL2.SYSTEM_ADDRESS()`) |
  | on L1, for a transaction that started on L2 | the account that sent the L1 transaction carrying it (normally the composer's batch poster) |

  Don't use `tx.origin` to find the user on the receiving chain
  ([other ways](patterns.md#5-find-the-original-caller)).
- **The composer simulates the transaction before it runs.** If state changes in between so
  that the transaction makes a different cross-chain call, it fails. Check its status with
  `eez_getCrossChainTransaction` before sending it again ([how](eez-rpc.md#5-track)).

## Results and reverts

- **A revert from a proxy doesn't say why.** The remote call may have reverted, or the call
  may not have been prepared. Don't write logic that depends on which one it was. To find the
  reason while developing, simulate with `eez_debugQuoteFee` ([how](eez-rpc.md#3-when-the-quote-fails-unsupported_transaction)).

## Reentrancy

The other chain can call you back while your call is still running; that is how round trips
work. A `nonReentrant` guard on the callback blocks it and breaks the flow. Guard the entry
point instead, and protect the callback by checking the caller and that an operation is
active.

## Reads

- **`eth_call` through a proxy doesn't work.** A view call through a proxy only works inside a
  transaction sent through the composer. Instead:
  - to see what a cross-chain call would do and return, simulate it with `eez_debugQuoteFee`
    on the EEZ RPC: it shows every call on both chains with its output
    ([how](eez-rpc.md#2-simulate-before-sending-eez_debugquotefee));
  - cross-chain `eth_estimateGas` works on the EEZ RPC;
  - to read state, call the other chain's RPC directly.
- **A read's callback needs its proxy deployed first.** If `B` on L2 calls back into L1
  during your read, deploy `proxy(B, L2)` on L1 beforehand. It is not created automatically
  during a read.

## ETH

- **`.transfer()` and `.send()` to a proxy always fail** (too little gas). Use
  `call{value: …}`. This also breaks WETH-style `withdraw` called through a proxy.
- **ETH sent to a proxy address before it is deployed is lost to the recipient.** Deploy the
  proxy first.
- **A contract receiving ETH from another chain needs `receive()`** or a payable function.

## Things that describe the proxy, not the remote contract

`address(proxy).balance`, `code.length` and `extcodehash` give the local proxy's values, not
the remote contract's. `delegatecall` to a proxy runs locally and doesn't go cross-chain.
`block.number`, `block.timestamp` and `chainid` are those of the chain the code runs on.

## Several transactions

One transaction through the composer is all-or-nothing. Several transactions are not: a flow
split into bridge → swap → bridge back can stop half-way. Make each step safe on its own.

## Tell your users

EEZ is early-stage and unaudited, and its owners can upgrade its contracts.
