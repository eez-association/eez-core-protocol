// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IEEZ} from "../IEEZ.sol";

interface IResponder {
    function process(uint256 amount) external;
}

interface IInitiator {
    function onResult(uint256 result) external;
}

/// @notice Chain X. `start` calls the other chain, which calls `onResult` back
///         before `start` returns. Same shape as a cross-chain flash loan.
contract Initiator {
    IEEZ public immutable eez;
    address public immutable responder; // address on the other chain
    uint64 public immutable responderRollupId;

    bool private active;
    bool private done;
    uint256 private result;

    constructor(IEEZ eez_, address responder_, uint64 responderRollupId_) {
        eez = eez_;
        responder = responder_;
        responderRollupId = responderRollupId_;
        eez_.getOrCreateCrossChainProxy(responder_, responderRollupId_);
    }

    function start(uint256 amount) external returns (uint256) {
        require(!active, "busy");
        active = true;
        done = false;

        address responderProxy = eez.computeCrossChainProxyAddress(responder, responderRollupId);
        IResponder(responderProxy).process(amount);

        require(done, "callback missing"); // the callback must really have happened
        active = false;
        return result;
    }

    function onResult(uint256 result_) external {
        require(msg.sender == eez.computeCrossChainProxyAddress(responder, responderRollupId), "unauthorized");
        require(active && !done, "no active operation");
        done = true;
        result = result_;
    }
}

/// @notice Chain Y. Does its part, then calls the initiator back.
contract Responder {
    IEEZ public immutable eez;
    address public immutable initiator; // address on the other chain
    uint64 public immutable initiatorRollupId;

    constructor(IEEZ eez_, address initiator_, uint64 initiatorRollupId_) {
        eez = eez_;
        initiator = initiator_;
        initiatorRollupId = initiatorRollupId_;
        eez_.getOrCreateCrossChainProxy(initiator_, initiatorRollupId_);
    }

    function process(uint256 amount) external {
        address initiatorProxy = eez.computeCrossChainProxyAddress(initiator, initiatorRollupId);
        require(msg.sender == initiatorProxy, "unauthorized");
        IInitiator(initiatorProxy).onResult(amount * 2);
    }
}
