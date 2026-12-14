// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IEEZ} from "../IEEZ.sol";

/// @notice Accepts calls only from one configured contract on one configured chain.
contract AuthenticatedReceiver {
    IEEZ public immutable eez;
    address public immutable counterpart; // contract address on the other chain
    uint64 public immutable counterpartRollupId; // 0 = L1

    mapping(address user => uint256) public credits;

    error Unauthorized();

    constructor(IEEZ eez_, address counterpart_, uint64 counterpartRollupId_) {
        eez = eez_;
        counterpart = counterpart_;
        counterpartRollupId = counterpartRollupId_;
    }

    /// @dev msg.sender is the counterpart's proxy on this chain. Check address AND rollup ID.
    modifier onlyCounterpart() {
        if (msg.sender != eez.computeCrossChainProxyAddress(counterpart, counterpartRollupId)) {
            revert Unauthorized();
        }
        _;
    }

    /// @notice The user is an explicit argument: msg.sender is the counterpart's proxy, not the user.
    function credit(address user, uint256 amount) external onlyCounterpart {
        credits[user] += amount;
    }

    /// @notice Accepts ETH sent from the counterpart (an empty call with value to this contract's proxy).
    receive() external payable onlyCounterpart {}
}
