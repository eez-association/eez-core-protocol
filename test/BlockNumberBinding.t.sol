// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.t.sol";
import {EEZ, ProofSystemBatchPerVerificationEntries} from "../src/EEZ.sol";
import {Rollup} from "../src/rollupContract/Rollup.sol";
import {ExecutionEntry} from "../src/interfaces/IEEZ.sol";

/// @notice Covers the `publicInputsHash` context bindings of
///         `ProofSystemBatchPerVerificationEntries`: per-rollup `builderData` (path coverage of
///         `Rollup.getCustomData` — 0 / recent block / `type(uint64).max` sentinel /
///         `BlockHashUnavailable` reverts — plus the binding guarantee that the returned
///         `customData` blob folds into `publicInputsHash` exactly as
///         `_verifyProofSystemBatch` computes it) and `bindMsgSenderInPublicInput` (the
///         submitter fold). Bindings are asserted with a pinned-hash `MockProofSystem`:
///         the mock only accepts the exact hash the test replicates off-band, so a
///         successful post proves the registry computed it.
contract BlockNumberBindingTest is Base {
    RollupHandle internal r;

    bytes32 internal constant STATE0 = keccak256("state-0");
    bytes32 internal constant STATE1 = keccak256("state-1");

    function setUp() public {
        setUpBase();
        r = _makeRollup(STATE0);
    }

    // ──────────────────────────────────────────────
    //  Builders
    // ──────────────────────────────────────────────

    /// @notice Single-PS / single-rollup batch with one immediate entry, bound to `blockNumber`.
    function _batchWithBlockNumber(uint64 blockNumber)
        internal
        view
        returns (ProofSystemBatchPerVerificationEntries memory batch)
    {
        ExecutionEntry[] memory entries = new ExecutionEntry[](1);
        entries[0] = _immediateEntry(r.id, STATE0, STATE1);
        batch = _singleSubBatch(r, entries, _emptyStaticEntries(), 1, 0);
        batch.rollupIdsWithProofSystems[0].builderData = bytes32(uint256(blockNumber));
    }

    /// @notice Mirrors `_verifyProofSystemBatch`'s two-stage publicInputsHash for the
    ///         single-PS / single-rollup shape built by `_batchWithBlockNumber`. `customData`
    ///         is the blob `Rollup.getCustomData` returns for the bound block.
    function _expectedPublicInputsHash(
        ProofSystemBatchPerVerificationEntries memory batch,
        bytes memory customData
    )
        internal
        view
        returns (bytes32)
    {
        bytes[] memory contexts = new bytes[](1);
        contexts[0] = customData;
        return _expectedPublicInputsHash(batch, contexts);
    }

    function _expectedPublicInputsHash(
        ProofSystemBatchPerVerificationEntries memory batch,
        bytes[] memory contexts
    )
        internal
        view
        returns (bytes32)
    {
        bytes32[] memory entryHashes = new bytes32[](batch.entries.length);
        for (uint256 i = 0; i < batch.entries.length; i++) {
            entryHashes[i] = keccak256(abi.encode(batch.entries[i]));
        }
        bytes32[] memory staticEntryHashes = new bytes32[](0);
        bytes32[] memory blobHashes = new bytes32[](0);

        bytes32[] memory customDataHashes = new bytes32[](contexts.length);
        bytes32 acc;
        for (uint256 i = 0; i < contexts.length; i++) {
            uint64 rid = batch.rollupIdsWithProofSystems[i].rollupId;
            customDataHashes[i] = keccak256(abi.encode(rid, contexts[i]));
            acc = keccak256(abi.encode(acc, rid, DEFAULT_VK));
        }
        bytes32 sharedPublicInput = keccak256(
            abi.encodePacked(
                abi.encode(entryHashes),
                abi.encode(staticEntryHashes),
                abi.encode(blobHashes),
                keccak256(batch.callData),
                abi.encode(customDataHashes),
                batch.bindMsgSenderInPublicInput ? address(this) : address(0) // this test contract is the submitter
            )
        );

        return keccak256(abi.encodePacked(sharedPublicInput, acc));
    }

    function _assertEntryApplied() internal view {
        assertEq(_getRollupState(r.id), STATE1, "immediate entry should have applied");
    }

    // ──────────────────────────────────────────────
    //  Path coverage
    // ──────────────────────────────────────────────

    function test_BuilderDataRejectsUpperBits() public {
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(0);
        bytes32 unsupported = bytes32(uint256(1) << 64);
        batch.rollupIdsWithProofSystems[0].builderData = unsupported;
        vm.expectRevert(abi.encodeWithSelector(Rollup.UnsupportedBuilderData.selector, unsupported));
        rollups.postAndVerifyBatch(batch);
    }

    function test_PerRollupBuilderDataBindsIndependentContexts() public {
        vm.roll(1000);
        vm.warp(123_456);
        RollupHandle memory other = _makeRollup(STATE0);
        ProofSystemBatchPerVerificationEntries memory batch =
            _twoRollupBatch(r.id, other.id, new ExecutionEntry[](0), _emptyStaticEntries(), 0, 0);
        bytes32 latest = bytes32(uint256(type(uint64).max));
        bytes32 historical = bytes32(uint256(990));
        bytes[] memory contexts = new bytes[](2);
        contexts[0] = abi.encode(block.timestamp, blockhash(999));
        contexts[1] = abi.encode(uint256(0), blockhash(990));
        ps.setExpectedPublicInputsHash(_expectedPublicInputsHash(batch, contexts));

        // Swapping the two rollups' context inputs must invalidate the pinned proof.
        batch.rollupIdsWithProofSystems[0].builderData = historical;
        batch.rollupIdsWithProofSystems[1].builderData = latest;
        vm.expectRevert(EEZ.InvalidProof.selector);
        rollups.postAndVerifyBatch(batch);

        batch.rollupIdsWithProofSystems[0].builderData = latest;
        batch.rollupIdsWithProofSystems[1].builderData = historical;
        rollups.postAndVerifyBatch(batch);
        assertEq(rollups.lastVerifiedBlock(uint64(r.id)), block.number);
        assertEq(rollups.lastVerifiedBlock(uint64(other.id)), block.number);
    }

    function test_RecentBlockNumber_Succeeds() public {
        vm.roll(1000);
        rollups.postAndVerifyBatch(_batchWithBlockNumber(999));
        assertEq(rollups.lastVerifiedBlock(uint64(r.id)), block.number);
        _assertEntryApplied();
    }

    function test_LatestSentinel_Succeeds() public {
        vm.roll(500);
        rollups.postAndVerifyBatch(_batchWithBlockNumber(type(uint64).max));
        _assertEntryApplied();
    }

    function test_CurrentBlockNumber_Reverts() public {
        vm.roll(1000);
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(1000);
        vm.expectRevert(abi.encodeWithSelector(Rollup.BlockHashUnavailable.selector, uint64(1000)));
        rollups.postAndVerifyBatch(batch);
    }

    function test_FutureBlockNumber_Reverts() public {
        vm.roll(1000);
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(2000);
        vm.expectRevert(abi.encodeWithSelector(Rollup.BlockHashUnavailable.selector, uint64(2000)));
        rollups.postAndVerifyBatch(batch);
    }

    function test_OlderThan256Blocks_Reverts() public {
        vm.roll(1000); // blockhash window is [744, 999]
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(743);
        vm.expectRevert(abi.encodeWithSelector(Rollup.BlockHashUnavailable.selector, uint64(743)));
        rollups.postAndVerifyBatch(batch);
    }

    // ──────────────────────────────────────────────
    //  publicInputsHash binding
    // ──────────────────────────────────────────────

    function test_OldestAvailableBlockAndNeighborBindExactHash() public {
        vm.roll(1000);
        for (uint64 number = 744; number <= 745; ++number) {
            bytes32 hash = keccak256(abi.encode(number));
            vm.setBlockhash(number, hash);
            assertEq(r.manager.getCustomData(bytes32(uint256(number))), abi.encode(uint256(0), hash));
        }
    }

    function test_ZeroBlockNumber_BindsNoContext() public {
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(0);
        // 0 sentinel → manager returns an empty blob.
        ps.setExpectedPublicInputsHash(_expectedPublicInputsHash(batch, ""));
        rollups.postAndVerifyBatch(batch);
        _assertEntryApplied();
    }

    function test_BlockNumber_BindsRealBlockHash() public {
        vm.roll(1000);
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(990);
        bytes32 expectedBlockHash = blockhash(990);
        assertTrue(expectedBlockHash != bytes32(0), "fixture: blockhash(990) must resolve");
        // Specific-block path: timestamp is 0 (historical timestamps unrecoverable on-chain).
        ps.setExpectedPublicInputsHash(_expectedPublicInputsHash(batch, abi.encode(uint256(0), expectedBlockHash)));
        rollups.postAndVerifyBatch(batch);
        _assertEntryApplied();
    }

    function test_LatestSentinel_BindsTimestampAndPrevBlockHash() public {
        vm.roll(500);
        vm.warp(123_456);
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(type(uint64).max);
        ps.setExpectedPublicInputsHash(
            _expectedPublicInputsHash(batch, abi.encode(block.timestamp, blockhash(block.number - 1)))
        );
        rollups.postAndVerifyBatch(batch);
        _assertEntryApplied();
    }

    /// @notice Non-vacuousness check for the pinned-hash tests: a batch bound to a different
    ///         block must produce a DIFFERENT publicInputsHash and fail verification.
    function test_DifferentBlockNumber_ChangesPublicInput() public {
        vm.roll(1000);
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(990);
        assertTrue(blockhash(990) != blockhash(991), "fixture: distinct block hashes required");
        // Pin the hash for block 991, then post a batch bound to 990.
        ps.setExpectedPublicInputsHash(_expectedPublicInputsHash(batch, abi.encode(uint256(0), blockhash(991))));
        vm.expectRevert(EEZ.InvalidProof.selector);
        rollups.postAndVerifyBatch(batch);
    }

    // ──────────────────────────────────────────────
    //  bindMsgSenderInPublicInput (submitter binding)
    // ──────────────────────────────────────────────

    function test_BindMsgSender_BoundSubmitter_Succeeds() public {
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(0);
        batch.bindMsgSenderInPublicInput = true;
        // Mirror folds address(this) — this contract is the submitter.
        ps.setExpectedPublicInputsHash(_expectedPublicInputsHash(batch, ""));
        rollups.postAndVerifyBatch(batch);
        _assertEntryApplied();
    }

    /// @notice A submitter-bound batch landed by ANY other sender must fail verification —
    ///         the front-running protection the flag exists for.
    function test_BindMsgSender_DifferentSubmitter_Reverts() public {
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(0);
        batch.bindMsgSenderInPublicInput = true;
        // Proof committed to address(this); a front-runner copies the calldata and submits.
        ps.setExpectedPublicInputsHash(_expectedPublicInputsHash(batch, ""));
        vm.prank(address(0xF807));
        vm.expectRevert(EEZ.InvalidProof.selector);
        rollups.postAndVerifyBatch(batch);
    }

    /// @notice Non-vacuousness: an unbound proof (committed to address(0)) does not verify a
    ///         bound batch, and vice versa — the flag genuinely changes the public input.
    function test_BindMsgSender_FlagMismatch_Reverts() public {
        ProofSystemBatchPerVerificationEntries memory batch = _batchWithBlockNumber(0);
        // Pin the UNBOUND hash (folds address(0)), then post with the flag set.
        ps.setExpectedPublicInputsHash(_expectedPublicInputsHash(batch, ""));
        batch.bindMsgSenderInPublicInput = true;
        vm.expectRevert(EEZ.InvalidProof.selector);
        rollups.postAndVerifyBatch(batch);
    }
}
