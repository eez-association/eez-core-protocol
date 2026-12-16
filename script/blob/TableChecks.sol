// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ExecutionEntry, StaticExecutionEntry} from "../../src/interfaces/IEEZ.sol";
import {
    ExecutionEntry as L2ExecutionEntry,
    StaticExecutionEntryL2 as L2StaticExecutionEntry
} from "../../src/interfaces/IEEZL2.sol";

// ─────────────────────────────────────────────────────────────────────────────
//  TableChecks — rejects tables that give conflicting answers for identical
//  inputs. The managers try every matching candidate and keep the first that
//  validates, so two candidates with identical inputs must carry the same answer;
//  the contracts cannot check this, the builder and prover must.
//
//  Identical inputs per lookup:
//   - reentrant row (L1 / L2): same key and same `rollingHash` checkpoint;
//   - L1 entry: same destination and `rollingHash` (seeded with the pre-state
//     roots and `proxyEntryHash`);
//   - L2 origin entry: the first matching key and checkpoint from the live cursor;
//   - L1 static row: same `proxyEntryHash`, destination, root pins and `rollingHash`;
//   - L2 static row: same `proxyEntryHash`, `expectedEntryIndex` and `rollingHash`.
//  Rows must then be identical; entries must share `success` and `returnData`
//  (their roots are excluded).
// ─────────────────────────────────────────────────────────────────────────────

library TableChecks {
    /// @dev `entry` is the host entry of conflicting reentrant rows, or `type(uint256).max`
    ///      when `first` / `second` index entries or static rows.
    error ConflictingAnswers(string table, uint256 entry, uint256 first, uint256 second);

    uint256 internal constant NO_ENTRY = type(uint256).max;

    function checkL1(ExecutionEntry[] memory entries, StaticExecutionEntry[] memory statics) internal pure {
        for (uint256 i; i < entries.length; i++) {
            for (uint256 j = i + 1; j < entries.length; j++) {
                if (
                    entries[i].destinationRollupId == entries[j].destinationRollupId
                        && entries[i].rollingHash == entries[j].rollingHash
                        && _answer(entries[i].success, entries[i].returnData)
                            != _answer(entries[j].success, entries[j].returnData)
                ) revert ConflictingAnswers("L1 entry", NO_ENTRY, i, j);
            }
            _checkL1Rows(entries[i], i);
        }
        for (uint256 i; i < statics.length; i++) {
            for (uint256 j = i + 1; j < statics.length; j++) {
                if (
                    statics[i].proxyEntryHash == statics[j].proxyEntryHash
                        && statics[i].destinationRollupId == statics[j].destinationRollupId
                        && statics[i].rollingHash == statics[j].rollingHash
                        && keccak256(abi.encode(statics[i].expectedRoots))
                            == keccak256(abi.encode(statics[j].expectedRoots))
                        && keccak256(abi.encode(statics[i])) != keccak256(abi.encode(statics[j]))
                ) revert ConflictingAnswers("L1 static entry", NO_ENTRY, i, j);
            }
        }
    }

    /// @notice Checks one L2 table (a `loadExecutionTable` / `executeIncomingCrossChainCall` unit).
    function checkL2(L2ExecutionEntry[] memory entries, L2StaticExecutionEntry[] memory statics) internal pure {
        for (uint256 i; i < entries.length; i++) {
            _checkL2Rows(entries[i], i);
        }
        for (uint256 i; i < statics.length; i++) {
            for (uint256 j = i + 1; j < statics.length; j++) {
                if (
                    statics[i].proxyEntryHash == statics[j].proxyEntryHash
                        && statics[i].expectedEntryIndex == statics[j].expectedEntryIndex
                        && statics[i].rollingHash == statics[j].rollingHash
                        && keccak256(abi.encode(statics[i])) != keccak256(abi.encode(statics[j]))
                ) revert ConflictingAnswers("L2 static entry", NO_ENTRY, i, j);
            }
        }
    }

    /// @dev Occurrences are stored in trace order. After rollback, an earlier row can answer again.
    ///      A successful call consumes the first matching row; a reverted call preserves the cursor.
    function nextL2OriginCursor(
        L2ExecutionEntry[] storage entries,
        uint256 cursor,
        uint256 occurrence
    )
        internal
        view
        returns (uint256)
    {
        L2ExecutionEntry storage entry = entries[occurrence];
        uint256 i = cursor;
        for (; i < occurrence; i++) {
            L2ExecutionEntry storage prior = entries[i];
            if (prior.proxyEntryHash != entry.proxyEntryHash || prior.rollingHash != entry.rollingHash) continue;
            if (prior.success != entry.success || keccak256(prior.returnData) != keccak256(entry.returnData)) {
                revert ConflictingAnswers("L2 entry", NO_ENTRY, i, occurrence);
            }
            break;
        }
        return entry.success ? i + 1 : cursor;
    }

    function _checkL1Rows(ExecutionEntry memory entry, uint256 entryIndex) private pure {
        for (uint256 i; i < entry.expectedL1ToL2Calls.length; i++) {
            for (uint256 j = i + 1; j < entry.expectedL1ToL2Calls.length; j++) {
                if (
                    entry.expectedL1ToL2Calls[i].expectedL1toL2Hash == entry.expectedL1ToL2Calls[j].expectedL1toL2Hash
                        && entry.expectedL1ToL2Calls[i].rollingHash == entry.expectedL1ToL2Calls[j].rollingHash
                        && keccak256(abi.encode(entry.expectedL1ToL2Calls[i]))
                            != keccak256(abi.encode(entry.expectedL1ToL2Calls[j]))
                ) revert ConflictingAnswers("L1 reentrant row", entryIndex, i, j);
            }
        }
    }

    function _checkL2Rows(L2ExecutionEntry memory entry, uint256 entryIndex) private pure {
        for (uint256 i; i < entry.expectedOutgoingCalls.length; i++) {
            for (uint256 j = i + 1; j < entry.expectedOutgoingCalls.length; j++) {
                if (
                    entry.expectedOutgoingCalls[i].expectedOutgoingHash
                            == entry.expectedOutgoingCalls[j].expectedOutgoingHash
                        && entry.expectedOutgoingCalls[i].rollingHash == entry.expectedOutgoingCalls[j].rollingHash
                        && keccak256(abi.encode(entry.expectedOutgoingCalls[i]))
                            != keccak256(abi.encode(entry.expectedOutgoingCalls[j]))
                ) revert ConflictingAnswers("L2 reentrant row", entryIndex, i, j);
            }
        }
    }

    function _answer(bool success, bytes memory returnData) private pure returns (bytes32) {
        return keccak256(abi.encode(success, returnData));
    }
}
