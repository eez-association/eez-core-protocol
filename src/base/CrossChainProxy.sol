// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IEEZ} from "../interfaces/IEEZ.sol";
import {ICrossChainProxy} from "../interfaces/ICrossChainProxy.sol";

/// @title CrossChainProxy
/// @notice Shared implementation of the cross-chain proxies, run through `EEZCrossChainBeaconProxy`
/// @dev Reads the EEZ address from the ERC-1967 beacon slot of the calling proxy. Dispatch follows the
///      OZ TransparentProxy pattern, keyed on caller AND selector: `executeOnBehalf` from EEZ forwards
///      directly to the destination. Every other call to a proxy, whatever its selector, is routed
///      through the cross-chain execution path via _fallback(). The `staticCheck()` selector runs the
///      static-context detector only when this contract is called directly, not through a proxy.
contract CrossChainProxy {
    // ──────────────────────────────────────────────
    //  Immutables
    // ──────────────────────────────────────────────

    /// @notice This contract's own address. Under delegatecall `address(this)` is the proxy instead.
    address internal immutable SELF;

    // ──────────────────────────────────────────────
    //  Transient state
    // ──────────────────────────────────────────────

    /// @dev Dummy transient variable used to detect STATICCALL context.
    ///      Writing to it reverts in a static context; the call to SELF in _fallback catches this.
    uint256 transient _staticDetector;

    // ──────────────────────────────────────────────
    //  Constants
    // ──────────────────────────────────────────────

    bytes4 private constant STATIC_CHECK_SELECTOR = bytes4(keccak256("staticCheck()"));

    /// @dev Gas cap for the static-context probe. TSTORE consumes the probe's gas in static context;
    ///      1,000 covers the mutable probe.
    uint256 private constant STATIC_CHECK_GAS = 1_000;

    // ──────────────────────────────────────────────
    //  Constructor
    // ──────────────────────────────────────────────

    /// @notice Stores this contract's own address, the target of the static-context probe.
    constructor() {
        SELF = address(this);
    }

    // ──────────────────────────────────────────────
    //  Call dispatch
    // ──────────────────────────────────────────────

    /// @notice Serves `executeOnBehalf` from EEZ and the `staticCheck()` probe; every
    ///         other call goes to `_fallback()`, which executes it as a cross-chain call on EEZ.
    /// @dev Check the caller before ABI decoding so selector collisions with malformed arguments
    ///      still reach the remote fallback. Use ICrossChainProxy for the EEZ forwarding ABI.
    fallback() external payable {
        // A direct call has no beacon. Skipping the read there keeps the staticCheck() probe within
        // STATIC_CHECK_GAS, which a cold storage read would exceed.
        address EEZ = address(this) == SELF ? address(0) : _getEEZ();

        // Allow executeOnBehalf only when called by EEZ.
        if (msg.sender == EEZ && msg.sig == ICrossChainProxy.executeOnBehalf.selector) {
            (address destination, uint64 callGas, bytes memory data) =
                abi.decode(msg.data[4:], (address, uint64, bytes));

            // Forward the call to `destination`. A nonzero `callGas` caps the gas it can use; 0 means no cap.
            // EEZ already gives this proxy call the same budget.
            // An EEZ STATICCALL keeps this CALL and its descendants in static context.
            (bool success, bytes memory result) = callGas == 0
                ? destination.call{value: msg.value}(data)
                : destination.call{value: msg.value, gas: callGas}(data);

            assembly {
                switch success
                case 0 { revert(add(result, 0x20), mload(result)) }
                default { return(add(result, 0x20), mload(result)) }
            }
        }

        // Handle the direct call used to detect static context.
        if (address(this) == SELF && msg.sig == STATIC_CHECK_SELECTOR) {
            // TSTORE halts in static context.
            _staticDetector = 0;
            return;
        }

        // Route all other calls through cross-chain execution.
        _fallback(EEZ);
    }

    // ──────────────────────────────────────────────
    //  Internal helpers
    // ──────────────────────────────────────────────

    /// @dev Returns the EEZ contract of the calling proxy, stored in its ERC-1967 beacon slot.
    // TODO: optimization: set the EEZ address in the constructor as an immutable to avoid this storage read.
    function _getEEZ() internal view returns (address) {
        return ERC1967Utils.getBeacon();
    }

    /// @dev Internal fallback that forwards the call to EEZ as a cross-chain execution.
    ///      Uses assembly return/revert which terminates the entire call context.
    ///
    ///      Static context detection: a call to staticCheck() attempts a transient store.
    ///      If it reverts we're in a STATICCALL — route to staticCrossChainCall (view) instead.
    ///
    ///      Result decoding:
    ///      The low-level `.call()` returns ABI-encoded return data. Since `executeCrossChainCall`
    ///      returns `bytes memory`, the raw `result` is double-encoded: the outer ABI encoding
    ///      wraps the inner `bytes` return value. We must `abi.decode(result, (bytes))` to unwrap
    ///      the inner bytes before returning them to the caller.
    ///      On revert, the raw revert data is not ABI-wrapped, so we forward it directly.
    /// @param EEZ EEZ contract of the calling proxy.
    function _fallback(address EEZ) internal {
        // Detect STATICCALL context: tstore reverts in static context, tload does not.
        // A separate call to staticCheck() isolates the tstore so we can catch the revert.
        // Optimization: call SELF directly instead of the proxy, which skips a second beacon lookup
        // and delegatecall and keeps the probe within STATIC_CHECK_GAS.
        (bool success,) = SELF.call{gas: STATIC_CHECK_GAS}(abi.encodeWithSelector(STATIC_CHECK_SELECTOR));
        bytes memory result;

        if (!success) {
            // Static context — look up pre-computed result via view function
            (success, result) = EEZ.staticcall(abi.encodeCall(IEEZ.staticCrossChainCall, (msg.sender, msg.data)));
        } else {
            // Normal context — execute cross-chain call
            (success, result) =
                EEZ.call{value: msg.value}(abi.encodeCall(IEEZ.executeCrossChainCall, (msg.sender, msg.data)));
        }

        if (success) {
            // Decode the inner `bytes` from the ABI-encoded return value
            result = abi.decode(result, (bytes));
        }

        assembly {
            switch success
            case 0 { revert(add(result, 0x20), mload(result)) }
            default { return(add(result, 0x20), mload(result)) }
        }
    }
}
