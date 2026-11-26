// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

/// @title IRollupContract
/// @notice Per-rollup contract interface — the canonical (or custom) handle that owns proof
///         system membership, vkeys, threshold, and ownership for a registered rollup. Held by the
///         central EEZ registry as `rollups[rid].rollupContract` and queried by the registry
///         during postAndVerifyBatch + root escape paths.
/// @dev The central EEZ contract holds the source of truth for root, ether balance,
///      the deferred queue, and the proxy registry. Everything that mutates a rollup's PS
///      group / threshold / owner happens on this contract; the only call back into the
///      central registry is `setRoot` (the owner escape hatch), which `EEZ` allows
///      because `msg.sender` equals the registered `rollupContract`.
interface IRollupContract {
    /// @notice Notification fired by `EEZ` when this contract becomes the registered manager
    ///         for a rollup via `EEZ.registerRollup`. The implementation MUST accept calls
    ///         only from the central `EEZ` registry and MUST authorize `registrant` under its
    ///         registration policy before accepting the initial state. The reference Rollup
    ///         requires `registrant` to be its current owner.
    /// @dev The rollupId is stored so that subsequent calls from this contract back into the
    ///      registry (`EEZ.setRoot(rid, root)`) can pass the id explicitly — the
    ///      registry has no reverse-lookup mapping from contract address to rollupId. The reference
    ///      Rollup accepts a single registration; a custom manager may track several ids.
    /// @param rollupId Id the registry assigned to this rollup.
    /// @param registrant Original caller of `EEZ.registerRollup`, forwarded by the registry.
    function rollupContractRegistered(uint64 rollupId, address registrant) external;

    /// @notice Bulk vkey lookup used by `EEZ.postAndVerifyBatch` for the
    ///         subset of proof systems this rollup chose for the batch.
    /// @dev Strict semantic: every `proofSystems[i]` MUST be allowed for this rollup. The
    ///      implementation MUST revert if any input is not allowed, and MUST revert if
    ///      `proofSystems.length` is below the manager's threshold. On success, every returned
    ///      vkey MUST be nonzero. EEZ only checks the array length and uses the vkeys as returned,
    ///      so a successful return is what certifies threshold and per-PS membership.
    /// @param proofSystems Proof-system subset selected for this rollup, in strictly increasing address order.
    /// @return vkeys Nonzero verification keys corresponding to proofSystems in input order.
    function checkProofSystemsAndGetVkeys(address[] calldata proofSystems)
        external
        view
        returns (bytes32[] memory vkeys);

    /// @notice Returns rollup-specific data that EEZ adds to this rollup's proof public input.
    /// @dev EEZ forwards `builderData` without reading it and commits only the returned bytes, so
    ///      they must contain everything the proof depends on. Typical uses: L1 block context
    ///      (e.g. `block.timestamp`, a `blockhash`) or state from another contract, such as the
    ///      latest message root of an async bridge. Reject any `builderData` that cannot be resolved.
    /// @param builderData Per-rollup input chosen by the batch builder; its meaning is defined by this rollup contract.
    /// @return customData Rollup-defined context bytes committed into the shared public input.
    function getCustomData(bytes32 builderData) external view returns (bytes memory customData);
}
