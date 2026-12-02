// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IEEZ} from "../IEEZ.sol";

/// @notice A contract on another chain.
interface ICounter {
    function increment() external returns (uint256);
    function counter() external view returns (uint256);
}

/// @notice Calls a counter that lives on another chain, as if it were local.
contract RemoteCaller {
    ICounter public immutable remoteCounter; // the counter's proxy on THIS chain

    constructor(IEEZ eez, address counterOnOtherChain, uint64 otherRollupId) {
        remoteCounter = ICounter(eez.getOrCreateCrossChainProxy(counterOnOtherChain, otherRollupId));
    }

    function incrementRemote() external returns (uint256) {
        return remoteCounter.increment(); // runs on the other chain, result comes back here
    }

    function readRemote() external view returns (uint256) {
        return remoteCounter.counter();
    }
}
