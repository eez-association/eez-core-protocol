# Patterns

Plain examples first; the caveats are in [app-caveats.md](app-caveats.md). Full compilable
files are in [assets/examples/](../assets/examples/), and testing is in
[testing-and-live.md](testing-and-live.md).

In the snippets, `eez` is the EEZ contract on the chain where the code runs
([IEEZ.sol](../assets/IEEZ.sol)). L1's rollup ID is `0`.

## 1. Call a contract on another chain

Call the contract's proxy on your chain, with the contract's normal ABI:

```solidity
ICounter remote = ICounter(eez.getOrCreateCrossChainProxy(counterOnL2, l2RollupId));
uint256 value = remote.increment(); // runs on L2, the result comes back here
```

Full file: [RemoteCaller.sol](../assets/examples/RemoteCaller.sol).

## 2. Handle a remote revert

```solidity
try remote.increment() returns (uint256 value) {
    // success
} catch {
    // the remote call reverted (or wasn't prepared)
}
```

## 3. Read state on another chain

```solidity
uint256 c = remote.counter(); // a view call through the proxy
```

This works inside a transaction sent through the composer, not from a frontend `eth_call`
([caveats](app-caveats.md#reads)).

## 4. Accept calls only from your contract on the other chain

`msg.sender` is the calling contract's proxy on your chain, so compare it with that proxy:

```solidity
require(msg.sender == eez.computeCrossChainProxyAddress(myContractOnL1, 0), "unauthorized");
```

Full file: [AuthenticatedReceiver.sol](../assets/examples/AuthenticatedReceiver.sol).

## 5. Find the original caller

On the other chain `msg.sender` is a proxy standing for the **original caller**: the address
on the other chain that called the proxy, whether it's a user's wallet or a contract. Some
ways to find out who that is:

**Ask EEZ who the proxy stands for.** `authorizedProxies` returns the original caller's
address and its rollup ID:

```solidity
(bool isProxy, address originalCaller, uint64 originalRollupId) = eez.authorizedProxies(msg.sender);
require(isProxy, "not a cross-chain caller");
balances[originalCaller][originalRollupId] += amount;
```

If a user's wallet called the proxy directly, this is the user. If the user went through a
contract, this is that contract, not the user behind it.

**Pass the user as a parameter** when the user goes through your contract, and trust it only
because the call comes from your contract's proxy:

```solidity
// L1: your contract
receiverProxy.credit(msg.sender /* the user */, amount);

// L2
function credit(address user, uint256 amount) external {
    require(msg.sender == eez.computeCrossChainProxyAddress(myContractOnL1, 0), "unauthorized");
    credits[user] += amount;
}
```

**Save the user before a round trip** (`user = msg.sender` in `start`), and use the saved
address in the callback, whose `msg.sender` is the other contract's proxy.

Or **use the proxy address itself as the user's account** on that chain: it is fixed and
unique per user and chain.

## 6. Send ETH to an address on another chain

```solidity
address proxy = eez.getOrCreateCrossChainProxy(recipient, rollupId);
(bool ok,) = proxy.call{value: amount}("");
require(ok);
```

## 7. Round trip in one transaction (callback)

Chain X calls chain Y, Y calls X back, and X checks the callback happened before finishing.
This is the shape of a cross-chain flash loan: borrow on X, use on Y, repay on X.

```solidity
// chain X
function start(uint256 amount) external returns (uint256) {
    require(!active, "busy");
    active = true;
    done = false; // reset, so a previous round trip's callback can't count for this one
    IResponder(responderProxy).process(amount); // Y calls onResult before this returns
    require(done, "callback missing");
    active = false;
    return result;
}

function onResult(uint256 r) external {
    require(msg.sender == responderProxy && active && !done);
    done = true;
    result = r;
}

// chain Y
function process(uint256 amount) external {
    require(msg.sender == initiatorProxy);
    IInitiator(initiatorProxy).onResult(amount * 2);
}
```

If the result belongs to the user, save `msg.sender` in `start` and use the saved address in
`onResult` ([pattern 5](#5-find-the-original-caller)).

Calls can nest deeper. A flash loan from an L1 lender to an L2 borrower: L2 borrower → L1
lender → L2 (bridge mints the loan), then L1 lender → L2 borrower callback → L1 (bridge
releases the repayment), and the lender checks its balance before returning.

Full file: [RoundTrip.sol](../assets/examples/RoundTrip.sol).

## 8. Use a token on another chain

Code on X can use a token on Y through the token's proxy on X. The token sees your contract's
proxy as `msg.sender`, so it moves tokens owned by that proxy:

```solidity
// runs on X
IERC20 tokenOnY = IERC20(eez.getOrCreateCrossChainProxy(tokenAddressOnY, rollupIdY));
tokenOnY.transfer(recipientOnY, amount); // pays from proxy(yourContract, X)'s balance on Y
```

- To give your contract tokens on Y, send them to `proxy(yourContract, X)` on Y.
- The token reads `to` / `spender` as addresses **on Y**. To approve a contract that lives on
  X, approve its proxy on Y.
- Preferred: instead of keeping tokens at the proxy, hold them in the user's wallet or in a
  companion contract on Y that your contract instructs through its proxy
  ([options](proxies-and-identity.md#whose-address-holds-what)).

## Ideas that fit

- An L2 app using L1 liquidity (flash loan, swap, lending) in one transaction.
- L2 features gated on L1 state (balances, NFTs) through cross-chain reads.
- Atomic arbitrage or routing across L1 and an L2.
- Bridges where tokens arrive and are used in the same transaction.
