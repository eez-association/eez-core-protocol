# Call-pattern limits

Call patterns EEZ and EEZL2 cannot represent faithfully.

## Gas-sensitive answers

Calls that differ only in the gas they receive cannot be told apart: gas is not part of
the lookup key (always on L1; on L2 when `USE_GAS_LEFT == false`). If a result depends
only on gas, the first matching row wins every time:

```solidity
function read() external view returns (uint256) {
    return gasleft() < 400_000 ? 1 : 2; // a proxy read always returns the first saved row
}
```
