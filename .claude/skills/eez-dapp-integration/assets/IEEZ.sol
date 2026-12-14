// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice The part of EEZ (L1) / EEZL2 (rollup) an application needs. Both expose these functions.
interface IEEZ {
    /// @notice Deploys the proxy representing `originalAddress` on rollup `originalRollupId`. Reverts if it exists.
    function createCrossChainProxy(address originalAddress, uint64 originalRollupId) external returns (address proxy);

    /// @notice Returns the proxy, deploying it first if needed.
    function getOrCreateCrossChainProxy(address originalAddress, uint64 originalRollupId)
        external
        returns (address proxy);

    /// @notice Address of the proxy, deployed or not.
    function computeCrossChainProxyAddress(address originalAddress, uint64 originalRollupId)
        external
        view
        returns (address);

    /// @notice Who a proxy stands for. `isProxy` is false for any other address.
    function authorizedProxies(address proxy)
        external
        view
        returns (bool isProxy, address originalAddress, uint64 originalRollupId);
}

/// @notice Extra getter on EEZL2: this rollup's ID. L1's rollup ID is always 0.
interface IEEZL2 is IEEZ {
    function ROLLUP_ID() external view returns (uint64);
}
