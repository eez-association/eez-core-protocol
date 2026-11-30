# Proxies, identity and value

The functions below exist on `EEZ` (L1) and `EEZL2` (each rollup). A minimal Solidity
interface is in [assets/IEEZ.sol](../assets/IEEZ.sol).

## Identifiers you need

| What | Value | How to get it |
| --- | --- | --- |
| L1 rollup ID | `0` | constant |
| Rollup ID of an L2 | nonzero `uint64` | `EEZL2.ROLLUP_ID()` on that L2. It is **not** `block.chainid`. |
| EEZ address (L1), EEZL2 address (L2) | addresses | `eez_composerInfo` ([how](eez-rpc.md#1-discover-contracts-and-chain-ids)) |
| Proxy of a contract on another chain | address | `computeCrossChainProxyAddress(thatContract, itsRollupId)` on **your** chain's EEZ |

Keep them in your deployment config, per network.

## Proxies

Every *(address, rollup ID)* pair has one proxy on each other chain, at a fixed address.
Anyone can deploy it:

```solidity
address remoteProxy = eez.getOrCreateCrossChainProxy(remoteContract, remoteRollupId);
```

- `computeCrossChainProxyAddress` returns the address without deploying anything.
- `getOrCreateCrossChainProxy` deploys it if needed and is safe to call again;
  `createCrossChainProxy` reverts if it already exists.
- The remote contract has no code on your chain, only its proxy does.
- You can't create a proxy for your own chain's rollup ID.

**Which proxies you must deploy:**

- The proxy you **call** (the target's proxy on your chain) must exist before you call it.
- The proxy that **makes** the call on the other chain (the caller's proxy, which is
  `msg.sender` there) is created automatically when the call runs.
- Exception: when a cross-chain **read** calls back into the reader's chain, the proxy making
  that callback is not created automatically. Deploy it first. Example: your contract on L1
  reads `B` on L2 and `B` calls back into L1 during the read, so `proxy(B, L2)` must already
  exist on L1.

## Calling a contract on another chain

```solidity
uint256 out = IRemote(remoteProxy).doSomething(amount);
```

- A call to an address with no code "succeeds" and does nothing, so a missing proxy fails
  silently. Deploy it first, and prefer typed calls that decode a return value.
- Return values and revert data come back exactly as the remote contract produced them.
- A view function called through the proxy is a cross-chain read ([caveats](app-caveats.md#reads)).

## Accepting calls from another chain

When a contract on another chain calls you, `msg.sender` is that contract's proxy on your
chain. Check it against the contract **and** rollup you expect:

```solidity
if (msg.sender != eez.computeCrossChainProxyAddress(counterpart, counterpartRollupId))
    revert Unauthorized();
```

To accept several callers, ask EEZ who a proxy stands for:

```solidity
(bool isProxy, address origAddr, uint64 origRid) = eez.authorizedProxies(msg.sender);
if (!isProxy || origAddr != counterpart || origRid != counterpartRollupId) revert Unauthorized();
```

- The same address on another rollup is a different caller with a different proxy, so always
  check the rollup ID.
- `msg.sender` is the proxy of the **original caller** on the other chain: the user's proxy if
  a user called directly, the calling contract's proxy if the user went through a contract.
  How to find it: [patterns.md](patterns.md#5-find-the-original-caller).
- On the receiving chain, `tx.origin` is a system or posting account, not the user
  ([what it returns](app-caveats.md#calling-the-other-chain)).

Example: [assets/examples/AuthenticatedReceiver.sol](../assets/examples/AuthenticatedReceiver.sol).

## Whose address holds what

On another chain, your contract acts through its proxy there: whatever it does on that chain,
it does as the proxy. You choose where the value sits between calls.

**Preferred: use proxies to carry calls, and hold value at an address you control on that
chain.** For a user, that's their own wallet: the same key has the same address on every
chain, so a contract on X can pay a user on Y with `tokenOnY.transfer(userWallet, amount)`
through the token's proxy. For a contract, deploy a companion contract on Y that holds the
assets and acts only on calls from your contract's proxy. Funds can then be moved by a
cross-chain call **or** by a normal transaction on Y. The cost: one more contract to deploy
and configure, and a contract's address is not the same on both chains unless you deploy it
with CREATE2 through the same factory.

**Also possible: hold value at the proxy.** The proxy is your contract's account on the other
chain. Tokens your contract on X owns on Y sit at `proxy(yourContract, X)` on Y; to fund it,
send tokens to that address, and approve it where needed. It's simpler, and it works when
designed carefully. The trade-off: only a cross-chain transaction from the original address
can move those funds, so they depend on the composer being available.

Either way:

- A user's own address on Y and their proxy on Y are two different accounts with separate
  balances.
- When you call an ERC20 on Y through its proxy, the token reads address arguments (`to`,
  `spender`) as addresses **on Y**. To approve a contract from your chain as spender, approve
  its proxy on Y.
- If the other side pulls tokens with `transferFrom` during a call, the approval must be on
  the proxy for that step. Approve only what the operation needs.

## Sending ETH

- An empty call with value to `proxy(recipient, rollupId)` sends ETH to `recipient` on that
  chain. Use `call{value: v}` (or a payable typed call) and check it succeeded. A contract
  recipient needs `receive()` or a payable function.
- `.transfer()` and `.send()` to a proxy always fail, because they forward too little gas.
  This also breaks WETH-style `withdraw` called through a proxy, since it pays with `.transfer()`.
- ETH sent to a proxy address before the proxy is deployed never reaches the recipient. Deploy
  the proxy first.
- Read calls can't carry value.