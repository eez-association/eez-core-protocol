// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {e2eRollupId, closingEtherBalance} from "../../../shared/E2EHelpers.sol";

import {Script, console} from "forge-std/Script.sol";
import {EEZ} from "../../../../../../src/EEZ.sol";
import {IEEZ} from "../../../../../../src/interfaces/IEEZ.sol";
import {EEZL2} from "../../../../../../src/L2/EEZL2.sol";
import {RollupUpdate, ExecutionEntry, StaticExecutionEntry} from "../../../../../../src/interfaces/IEEZ.sol";
import {
    ExecutionEntry as L2ExecutionEntry,
    StaticExecutionEntryL2 as L2StaticExecutionEntry,
    CrossChainCall,
    ExpectedOutgoingCrossChainCall
} from "../../../../../../src/interfaces/IEEZL2.sol";
import {ComputeExpectedBase} from "../../../shared/ComputeExpectedBase.sol";
import {
    output,
    CHEATS,
    getOrCreateProxy,
    crossChainCallHash,
    noStaticEntries,
    noNestedActions,
    noL2StaticEntries,
    noCalls,
    RollingHashBuilder,
    immediateSingleRollupBatch,
    HashStep
} from "../../../shared/E2EHelpers.sol";

// ═══════════════════════════════════════════════════════════════════════
//  Bridge scenario — L1→L2 with ETH value transfer, two-sided
//
//  L1 side (Execute):
//    BridgeSender.bridge{value: bridgeAmount()}() → L2_PROXY.call{value: bridgeAmount()}("")
//    → EEZ.executeCrossChainCall consumes the L1 entry; manager balance grows by bridgeAmount()
//    (the RollupUpdate's newEtherBalance records the cross-chain effect on L2's view).
//
//  L2 side (ExecuteL2):
//    SYSTEM_ADDRESS calls managerL2.executeIncomingCrossChainCall{value: bridgeAmount()}(...)
//    → _processIncomingCalls forwards through the source proxy into BridgeReceiver, which
//    accepts the ETH via receive(). After: BridgeReceiver.balance == bridgeAmount().
// ═══════════════════════════════════════════════════════════════════════

uint64 constant MAINNET_ROLLUP_ID = 0;

// Defaults to the 0.00001 ETH that bridgeL2 releases. Override the L1-to-L2
// deposit per run with E2E_BRIDGE_AMOUNT_WEI; bridgeL2's amount is unchanged.
// All script-side transaction fields and expected tables use the same value.
function bridgeAmount() view returns (uint256 amount) {
    amount = CHEATS.envOr("E2E_BRIDGE_AMOUNT_WEI", uint256(0.00001 ether));
    require(amount > 0 && amount <= uint256(uint192(type(int192).max)), "invalid bridge amount");
}

/// @notice Minimal user contract: receives a value-bearing call and forwards it to the L2 proxy.
contract BridgeSender {
    address public immutable L2_PROXY;
    address public immutable L2_DESTINATION;

    constructor(address l2Proxy, address l2Destination) {
        L2_PROXY = l2Proxy;
        L2_DESTINATION = l2Destination;
    }

    function bridge() external payable {
        (bool ok,) = L2_PROXY.call{value: msg.value}("");
        require(ok, "bridge failed");
    }
}

/// @notice Minimal L2-side receiver: accepts ETH via receive() so the bridged value lands here.
contract BridgeReceiver {
    receive() external payable {}
}

abstract contract BridgeActions {
    function _callHash(address l2Destination, address sender) internal view returns (bytes32) {
        return crossChainCallHash(false, sender, MAINNET_ROLLUP_ID, l2Destination, e2eRollupId(), bridgeAmount(), "");
    }

    function _l1Entries(address l2Destination, address sender) internal view returns (ExecutionEntry[] memory entries) {
        RollupUpdate[] memory deltas = new RollupUpdate[](1);
        deltas[0] = RollupUpdate({
            rollupId: e2eRollupId(),
            currentRoot: keccak256("l2-initial-state"),
            newRoot: keccak256("l2-state-after-bridge"),
            newEtherBalance: closingEtherBalance(e2eRollupId(), int256(bridgeAmount()))
        });

        bytes32 proxyEntryHash = _callHash(l2Destination, sender);
        entries = new ExecutionEntry[](1);
        entries[0] = ExecutionEntry({
            rollupUpdates: deltas,
            proxyEntryHash: proxyEntryHash,
            destinationRollupId: e2eRollupId(),
            l2ToL1Calls: noCalls(),
            expectedL1ToL2Calls: noNestedActions(),
            // No L1-side calls: the bridge is pure value transfer, so the rolling hash is just the
            // entry-begin seed (state deltas + proxyEntryHash).
            rollingHash: RollingHashBuilder.entryBegin(deltas, proxyEntryHash),
            success: true,
            returnData: ""
        });
    }

    function _l2Entries(
        address l2Destination,
        address sender
    )
        internal
        view
        returns (L2ExecutionEntry[] memory entries)
    {
        CrossChainCall[] memory calls = new CrossChainCall[](1);
        calls[0] = CrossChainCall({
            gas: 0,
            revertNextNCalls: 0,
            isStatic: false,
            sourceAddress: sender,
            sourceRollupId: MAINNET_ROLLUP_ID,
            targetAddress: l2Destination,
            value: bridgeAmount(),
            data: ""
        });

        bytes32 proxyEntryHash = _callHash(l2Destination, sender);
        // L2-side cross-chain call hash: targetRollupId folded as the L2's own id (ROLLUP_ID).
        bytes32 ccHash = _callHash(l2Destination, sender);
        bytes32 rh = RollingHashBuilder.entryBeginL2(proxyEntryHash);
        rh = RollingHashBuilder.appendCallBegin(rh, ccHash);
        rh = RollingHashBuilder.appendCallEnd(rh, true, "");

        entries = new L2ExecutionEntry[](1);
        entries[0] = L2ExecutionEntry({
            proxyEntryHash: proxyEntryHash,
            incomingCalls: calls,
            expectedOutgoingCalls: new ExpectedOutgoingCrossChainCall[](0),
            rollingHash: rh,
            success: true,
            returnData: ""
        });
    }
}

/// @title DeployL2 — deploy the real L2 receiver that will accept the bridged ETH.
/// Outputs: L2_DESTINATION
contract DeployL2 is Script {
    function run() external {
        vm.startBroadcast();
        BridgeReceiver receiver = new BridgeReceiver();
        output("L2_DESTINATION", address(receiver));
        vm.stopBroadcast();
    }
}

/// @title Deploy — on L1, create L2-destination proxy + deploy BridgeSender
/// Env: ROLLUPS, L2_DESTINATION
/// Outputs: L2_PROXY, BRIDGE_SENDER
contract Deploy is Script {
    function run() external {
        address rollupsAddr = vm.envAddress("ROLLUPS");
        address l2DestAddr = vm.envAddress("L2_DESTINATION");

        vm.startBroadcast();
        EEZ rollups = EEZ(rollupsAddr);

        address l2Proxy = getOrCreateProxy(IEEZ(address(rollups)), l2DestAddr, e2eRollupId());

        BridgeSender sender = new BridgeSender(l2Proxy, l2DestAddr);
        output("L2_PROXY", l2Proxy);
        output("BRIDGE_SENDER", address(sender));
        vm.stopBroadcast();
    }
}

/// @title ExecuteL2 — local mode: system-driven L2 simulation of the bridged ETH.
/// @dev SYSTEM_ADDRESS attaches the same `value` as the L1 entry; managerL2 forwards
///      it through the lazily-created source proxy into BridgeReceiver.receive().
/// Env: MANAGER_L2, L2_DESTINATION, BRIDGE_SENDER
contract ExecuteL2 is Script, BridgeActions {
    function run() external {
        address managerAddr = vm.envAddress("MANAGER_L2");
        address l2DestAddr = vm.envAddress("L2_DESTINATION");
        address senderAddr = vm.envAddress("BRIDGE_SENDER");

        vm.startBroadcast();
        EEZL2(managerAddr).executeIncomingCrossChainCall{value: bridgeAmount()}(
            _l2Entries(l2DestAddr, senderAddr), noL2StaticEntries()
        );

        console.log("done");
        console.log("L2 receiver balance=%s", l2DestAddr.balance);
        vm.stopBroadcast();
    }
}

/// @title Execute — local mode: postAndVerifyBatch tx + bridge{value: bridgeAmount()}() tx from the EOA.
///        The runner mines both in one block (execute_l1_same_block), satisfying the
///        same-block consumption gate.
contract Execute is Script, BridgeActions {
    function run() external {
        address rollupsAddr = vm.envAddress("ROLLUPS");
        address proofSystemAddr = vm.envAddress("PROOF_SYSTEM");
        address l2DestAddr = vm.envAddress("L2_DESTINATION");
        address senderAddr = vm.envAddress("BRIDGE_SENDER");

        vm.startBroadcast();
        EEZ(rollupsAddr)
            .postAndVerifyBatch(
                immediateSingleRollupBatch(
                    proofSystemAddr, e2eRollupId(), _l1Entries(l2DestAddr, senderAddr), noStaticEntries()
                )
            );
        BridgeSender(senderAddr).bridge{value: bridgeAmount()}();
        console.log("done");
        vm.stopBroadcast();
    }
}

/// @title ExecuteNetwork — network mode: outputs user tx fields
contract ExecuteNetwork is Script {
    function run() external view {
        address target = vm.envAddress("BRIDGE_SENDER");
        console.log("TARGET=%s", target);
        console.log("VALUE=%s", bridgeAmount());
        console.log("CALLDATA=%s", vm.toString(abi.encodeWithSelector(BridgeSender.bridge.selector)));
    }
}

contract ComputeExpected is ComputeExpectedBase, BridgeActions {
    function _name(address a) internal view override returns (string memory) {
        if (a == vm.envAddress("L2_DESTINATION")) return "L2Destination";
        if (a == vm.envAddress("BRIDGE_SENDER")) return "BridgeSender";
        return _shortAddr(a);
    }

    function run() external view {
        address l2DestAddr = vm.envAddress("L2_DESTINATION");
        address senderAddr = vm.envAddress("BRIDGE_SENDER");

        ExecutionEntry[] memory l1 = _l1Entries(l2DestAddr, senderAddr);
        L2ExecutionEntry[] memory l2 = _l2Entries(l2DestAddr, senderAddr);
        bytes32 l1Hash = _entryHash(l1[0]);
        bytes32 l2Hash = _entryHash(l2[0]);

        console.log("EXPECTED_L1_HASHES=[%s]", vm.toString(l1Hash));
        console.log("EXPECTED_L2_HASHES=[%s]", vm.toString(l2Hash));
        console.log("EXPECTED_L1_CALL_HASHES=[%s]", vm.toString(l1[0].proxyEntryHash));
        _printL2CallHashes(l2);
        _printL1Table(l1);
        _printL1Steps(l1, new HashStep[][](1)); // entry 0: seed only, no folds
        _printL2Table(l2);

        console.log("");
        console.log("=== EXPECTED L1 TABLE (1 entry, value bridge) ===");
        _logEntry(0, l1[0]);

        console.log("");
        console.log("=== EXPECTED L2 TABLE (1 entry, value receive) ===");
        _logL2Entry(0, l2[0]);
    }
}
