// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IEEZ, ProxyInfo, RollupUpdate} from "../interfaces/IEEZ.sol";
import {EEZCrossChainBeaconProxyBytecode} from "./EEZCrossChainBeaconProxyBytecode.sol";

/// @title EEZBase
/// @notice Direction-neutral shared base for the L1 (`EEZ`) and L2 (`EEZL2`) cross-chain managers.
/// @dev Holds ONLY the machinery that is identical on both sides AND never names a direction-
///      specific execution struct (those structs differ per side — `IEEZ.sol` vs `IEEZL2.sol`):
///        - Rolling-hash tag constants, the `_rollingHash` accumulator, and the fold helpers
///          (they operate on primitives; the one exception, `_rollingHashEntryBegin`, takes L1's
///          `RollupUpdate[]`, documented on the function).
///        - The neutral transient pointer `_currentEntryIndex` (which entry the child is executing).
///        - The `authorizedProxies` registry, the external `createCrossChainProxy` entry point,
///          and the internal CREATE2 deploy helper (`_createCrossChainProxyInternal`).
///        - Pure / view helpers (`computeCrossChainCallHash`, `computeCrossChainProxyAddress`).
///        - The `ContextResult` revert transport and its decoder (`_decodeContextResult`), the
///          `onlySelf` guard for self-call rollback scopes, and `_revertWith`.
///        - The set of errors / events that mean the same thing on both contracts and carry no
///          direction in their name.
///
///      What lives in the children (`EEZ` / `EEZL2`) instead, because it names the per-side
///      execution structs or a per-side cursor:
///        - The reentrant-table cursor — `_lastL1ToL2CallConsumed` on L1, `_lastOutgoingCallConsumed`
///          on L2 — and `_insideExecution()` (L1 derives it from its transient allowed-set count, L2 from
///          a dedicated `_executing` flag). The flat-call position is a plain local index in
///          `_processL2ToL1Calls` on L1 / `_processIncomingCalls` on L2 (no transient cursor).
///        - `_processL2ToL1Calls` / `_processIncomingCalls` (active call array by `memory`), `_consumeNestedCall`,
///          `_consumeAndExecute`(`Entry`), the active reentrant-table accessor (L1:
///          `_getExpectedL1toL2Calls`; L2: `_getExpectedOutgoingCalls`), the candidate attempts
///          (`_attemptExecuteEntry`, `_attemptNestedCall`), `_resolveStaticEntry`,
///          `_processStaticL2ToL1Calls` on L1 / `_processStaticIncomingCalls` on L2,
///          and `staticCrossChainCall`.
///        - The per-side events and errors (L1: `EntryExecuted`, `CallResult`, …;
///          L2: `EntryExecuted`, `CallResult`, …).
abstract contract EEZBase is IEEZ {
    // ──────────────────────────────────────────────
    //  Rolling-hash tag constants
    // ──────────────────────────────────────────────
    uint8 internal constant CALL_BEGIN = 1;
    uint8 internal constant CALL_END = 2;
    uint8 internal constant NESTED_BEGIN = 3;
    uint8 internal constant NESTED_END = 4;
    uint8 internal constant CALL_NOT_FOUND = 5;
    uint8 internal constant CALL_INSUFFICIENT_GAS = 6;

    /// @notice Readable `isStatic` argument for `computeCrossChainCallHash` on non-static (call) paths.
    bool internal constant NOT_STATIC_CALL = false;

    /// @notice Readable `isStatic` argument for `computeCrossChainCallHash` on static (read-only) paths.
    bool internal constant IS_STATIC = true;

    /// @notice `callGas` argument for `computeCrossChainCallHash` when the hash must not depend on gas.
    ///         L1 always passes this constant, so every L1 hash is gas-independent.
    ///         L2 passes it when hashing the incoming calls it executes from the table (the `CALL_BEGIN`
    ///         folds), and in two places passes a real gas value instead: a call leaving the L2 folds
    ///         `gasleft()` when `USE_GAS_LEFT` is set (this constant otherwise), and
    ///         `executeIncomingCrossChainCall` verifies the inbound call with that call's own `gas` field.
    uint64 internal constant ZERO_CALL_GAS = 0;

    /// @dev Estimated dispatch and account-access overhead across EEZ -> proxy -> destination.
    ///      Excludes payload processing and ETH transfers, which are estimated separately.
    uint256 internal constant ESTIMATED_FIXED_CALL_OVERHEAD = 10_000;

    // ──────────────────────────────────────────────
    //  Immutables
    // ──────────────────────────────────────────────

    /// @notice `CrossChainProxy` contract that every cross-chain proxy delegates to.
    /// @dev This contract is the proxies' beacon: they read this value on each call. It changes only
    ///      by upgrading EEZ, which upgrades all proxies at once.
    address public immutable getCrossChainProxyImplementation;

    /// @notice Provider of the pinned proxy creation code, deployed with this implementation.
    EEZCrossChainBeaconProxyBytecode public immutable PROXY_INIT_CODE_PROVIDER_CONTRACT;

    /// @notice Cached hash of the argument-free proxy creation code for CREATE2 address prediction.
    /// @dev The proxy captures its deploying EEZ contract via msg.sender, so this hash is also
    ///      valid when EEZ runs through delegatecall. CREATE2 binds the deployer address separately.
    bytes32 public immutable PROXY_INIT_CODE_HASH;

    // ──────────────────────────────────────────────
    //  Storage shared with children
    // ──────────────────────────────────────────────

    /// @notice Mapping of authorized CrossChainProxy contracts to their identity
    mapping(address proxy => ProxyInfo info) public authorizedProxies;

    // ──────────────────────────────────────────────
    //  Transient execution state shared with children
    // ──────────────────────────────────────────────

    /// @notice Transient rolling hash accumulating tagged events across the entire entry
    bytes32 transient _rollingHash;

    /// @notice The current execution entry being processed.
    /// @dev L1 uses this to index `_transientEntries` while a batch is mid-flight, otherwise
    ///      `verificationByRollup[_currentEntryRollupId].entryQueue`. L2 always indexes `entries`.
    ///      Both meanings are consistent — the child decides where the cursor points.
    uint256 transient _currentEntryIndex;

    // ──────────────────────────────────────────────
    //  Events
    // ──────────────────────────────────────────────

    /// @notice Emitted when a new CrossChainProxy is deployed and registered
    event CrossChainProxyCreated(
        address indexed proxy, address indexed originalAddress, uint64 indexed originalRollupId
    );

    /// @notice Emitted when a cross-chain call is executed via proxy
    event CrossChainCallExecuted(
        bytes32 indexed crossChainCallHash, address indexed proxy, address sourceAddress, bytes callData, uint256 value
    );

    // ──────────────────────────────────────────────
    //  Errors
    // ──────────────────────────────────────────────

    /// @notice Error when caller is not a registered CrossChainProxy
    error UnauthorizedProxy();

    /// @notice Error when a self-call-only entry point (`executeInContextAndRevert`,
    ///         L1's `_attemptExecuteImmediateL2Txs`) is called by an external address
    error NotSelf();

    /// @notice Error when no matching execution entry exists for the call hash
    error ExecutionNotFound();

    /// @notice Error when the computed rolling hash doesn't match the entry's `rollingHash`
    error RollingHashMismatch();

    /// @notice Error when an entry begins while `_rollingHash` is still non-zero — a prior
    ///         entry left the accumulator un-reset (it must be cleared between entries)
    error RollingHashNotCleared();

    /// @notice Carries execution results out of a reverted context
    /// @dev Direction-neutral transport. A no-match folds CALL_NOT_FOUND into `_rollingHash`, which
    ///      is carried in the first field, so the isolated frame's not-found survives the revert with
    ///      no separate flag.
    error ContextResult(bytes32 rollingHash, uint256 reentrantConsumed);

    /// @notice Error when `executeInContextAndRevert` reverts with an unexpected error
    error UnexpectedContextRevert(bytes revertData);

    /// @notice A forwarded cross-chain call cannot target this EEZ manager.
    error EEZDestinationForbidden();

    /// @notice CREATE2 of a CrossChainProxy failed.
    /// @dev Named so a failed deployment is never mistaken for out of gas (empty revert data).
    error ProxyDeploymentFailed();

    /// @notice Error when a static sub-call targets an un-deployed proxy
    /// @dev STATICCALL to a codeless address returns `(true, "")`; prover could pre-hash that.
    error StaticCallProxyNotDeployed(address sourceProxy);

    /// @notice Error when a call marked `isStatic` was loaded carrying ETH value.
    /// @dev A STATICCALL cannot transfer value, so a non-zero `value` on a static call is a
    ///      malformed entry. We reject it explicitly rather than silently dropping the value.
    error StaticCallWithValue();

    /// @notice A static sub-call cannot be dispatched with its declared gas cap.
    error InsufficientCallGas(uint64 callGas);

    /// @notice Error when a sub-call of a static resolution is not marked `isStatic`.
    /// @dev Those calls run via STATICCALL whatever the flag says, and the untagged static rolling
    ///      hash folds only `(success, retData)` — so an unchecked `false` would let a proven
    ///      state-changing call execute read-only undetected.
    error NonStaticSubCall();

    /// @notice Error when a static-resolution sub-call carries a `revertNextNCalls` span — there is
    ///         no state to roll back. Defensive check of a prover constraint.
    error StaticCallWithRevertSpan();

    /// @notice Error when a proxy is requested for an address on THIS manager's own network.
    /// @dev A CrossChainProxy stands in for a REMOTE address; a same-network proxy is meaningless
    ///      and unsafe. L1 (EEZ) forbids `MAINNET_ROLLUP_ID` (0); L2 (EEZL2) forbids its own
    ///      `ROLLUP_ID`. Enforced in `_createCrossChainProxyInternal`, so every creation path
    ///      (`createCrossChainProxy`, `getOrCreateCrossChainProxy`, execution) is covered.
    error SameNetworkProxy(uint64 rollupId);

    /// @notice The constructor was given a proxy implementation without code.
    /// @dev A proxy delegating to a codeless address would report success without executing anything.
    error InvalidCrossChainProxyImplementation();

    // ──────────────────────────────────────────────
    //  Constructor
    // ──────────────────────────────────────────────

    /// @notice Sets the proxies' implementation, deploys the pinned bytecode provider and caches its
    ///         CREATE2 init-code hash.
    /// @param _crossChainProxyImplementation Deployed `CrossChainProxy` contract
    constructor(address _crossChainProxyImplementation) {
        if (_crossChainProxyImplementation.code.length == 0) revert InvalidCrossChainProxyImplementation();
        getCrossChainProxyImplementation = _crossChainProxyImplementation;

        EEZCrossChainBeaconProxyBytecode bytecodeProvider = new EEZCrossChainBeaconProxyBytecode();
        PROXY_INIT_CODE_PROVIDER_CONTRACT = bytecodeProvider;
        PROXY_INIT_CODE_HASH = keccak256(bytecodeProvider.getProxyBytecode());
    }

    // ──────────────────────────────────────────────
    //  Modifiers
    // ──────────────────────────────────────────────

    /// @dev Only allow the contract itself to call them, meant for internal functions that need try/catch pattern.
    modifier onlySelf() {
        if (msg.sender != address(this)) revert NotSelf();
        _;
    }

    // ──────────────────────────────────────────────
    //  Proxy creation
    // ──────────────────────────────────────────────

    /// @notice This manager's own network rollup id — a proxy may NOT be created for it.
    /// @dev L1 (EEZ) returns `MAINNET_ROLLUP_ID` (0); L2 (EEZL2) returns its own `ROLLUP_ID`.
    /// @return Identifier of this manager's own network, which cannot be a proxy's remote network.
    function _getRollupId() internal view virtual returns (uint64);

    /// @notice Standard beacon getter; same value as `getCrossChainProxyImplementation`.
    /// @dev OpenZeppelin's BeaconProxy constructor calls it to validate the beacon. It is the cross-chain
    ///      proxies' implementation, not the implementation of this EEZ contract.
    /// @return Address of the deployed `CrossChainProxy` contract.
    function implementation() external view returns (address) {
        return getCrossChainProxyImplementation;
    }

    /// @notice Creates a new CrossChainProxy for an address on another rollup
    /// @param originalAddress The address this proxy represents on the source rollup
    /// @param originalRollupId The source rollup ID
    /// @return proxy The deployed proxy address
    function createCrossChainProxy(address originalAddress, uint64 originalRollupId) external returns (address proxy) {
        return _createCrossChainProxyInternal(originalAddress, originalRollupId);
    }

    /// @notice Returns the authorized proxy for a remote address, deploying it if needed.
    /// @dev A same-network proxy can never be authorized, so that case always reaches the
    ///      deploy helper and reverts `SameNetworkProxy` there.
    /// @param originalAddress The address this proxy represents on the source rollup
    /// @param originalRollupId The source rollup ID
    /// @return proxy The existing or newly deployed proxy address
    function getOrCreateCrossChainProxy(
        address originalAddress,
        uint64 originalRollupId
    )
        public
        returns (address proxy)
    {
        proxy = computeCrossChainProxyAddress(originalAddress, originalRollupId);
        if (!authorizedProxies[proxy].isProxy) {
            proxy = _createCrossChainProxyInternal(originalAddress, originalRollupId);
        }
    }

    /// @notice Deploys a CrossChainProxy via CREATE2 and registers it as authorized
    /// @param originalAddress Remote address represented by the new proxy.
    /// @param originalRollupId Remote rollup ID; must differ from this manager's own network.
    /// @return proxy Newly deployed and authorized proxy address.
    function _createCrossChainProxyInternal(
        address originalAddress,
        uint64 originalRollupId
    )
        internal
        returns (address proxy)
    {
        // A proxy stands in for a REMOTE address — never one on this manager's own network.
        if (originalRollupId == _getRollupId()) revert SameNetworkProxy(originalRollupId);
        bytes32 salt = keccak256(abi.encodePacked(originalRollupId, originalAddress));
        proxy = _deployCrossChainProxy(salt);
        authorizedProxies[proxy] = ProxyInfo(true, originalAddress, originalRollupId);
        emit CrossChainProxyCreated(proxy, originalAddress, originalRollupId);
    }

    /// @notice  Deploys a CrossChainProxy via CREATE2
    /// @dev Get the proxy bytecode from provider contract, reducing the bytecode on this contract.
    function _deployCrossChainProxy(bytes32 salt) internal returns (address proxy) {
        bytes memory creationCode = PROXY_INIT_CODE_PROVIDER_CONTRACT.getProxyBytecode();
        assembly ("memory-safe") {
            proxy := create2(0, add(creationCode, 32), mload(creationCode), salt)
        }
        if (proxy == address(0)) revert ProxyDeploymentFailed();
    }

    /// @notice Computes the deterministic CREATE2 address for a CrossChainProxy
    /// @param originalAddress The address this proxy represents on the source rollup
    /// @param originalRollupId The source rollup ID
    /// @return Predicted proxy address, whether or not the proxy has been deployed.
    function computeCrossChainProxyAddress(
        address originalAddress,
        uint64 originalRollupId
    )
        public
        view
        returns (address)
    {
        bytes32 salt = keccak256(abi.encodePacked(originalRollupId, originalAddress));
        return
            address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, PROXY_INIT_CODE_HASH))))
            );
    }

    // ──────────────────────────────────────────────
    //  Cross-chain call hash helper
    // ──────────────────────────────────────────────

    /// @notice Computes the cross-chain call hash from individual fields. Public so off-chain
    ///         tooling can derive the hash for a planned cross-chain call.
    /// @dev Ordered isStatic → FROM (source pair) → TO (target pair) → value → callGas → data;
    ///      reordering would break every on-chain hash check and every off-chain tool that
    ///      pre-computes the hash. `isStatic` makes a read-only call hash distinctly from an
    ///      otherwise-identical state-changing one. `callGas` is zero except on L2: an inbound call
    ///      binds its own `gas` field, and an outgoing call binds the observed gas when `USE_GAS_LEFT`.
    /// @param isStatic Whether the cross-chain call is read-only.
    /// @param sourceAddress Original caller address on the source rollup.
    /// @param sourceRollupId Identifier of the source rollup.
    /// @param targetAddress Destination address on the target rollup.
    /// @param targetRollupId Identifier of the target rollup.
    /// @param value Ether value bound to the call.
    /// @param callGas Gas field committed into the call identity according to the calling path's gas policy.
    /// @param data Calldata bound to the call.
    /// @return Keccak256 hash of the ABI-encoded call fields in protocol order.
    function computeCrossChainCallHash(
        bool isStatic,
        address sourceAddress,
        uint64 sourceRollupId,
        address targetAddress,
        uint64 targetRollupId,
        uint256 value,
        uint64 callGas,
        bytes memory data
    )
        public
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encode(isStatic, sourceAddress, sourceRollupId, targetAddress, targetRollupId, value, callGas, data)
        );
    }

    // ──────────────────────────────────────────────
    //  Revert helpers
    // ──────────────────────────────────────────────

    /// @notice Reverts with `data` verbatim.
    /// @param data Revert payload to re-raise.
    function _revertWith(bytes memory data) internal pure {
        assembly ("memory-safe") {
            revert(add(data, 32), mload(data))
        }
    }

    /// @notice Decodes a `ContextResult` revert payload returned by `executeInContextAndRevert`.
    /// @dev Requires the selector and at least 68 bytes (4 + 2*32). The two loads ignore trailing bytes.
    /// @param revertData Raw revert payload expected to encode ContextResult.
    /// @return rollingHash Accumulator value reported by the reverted execution context.
    /// @return reentrantConsumed Reentrant-table cursor reported by the reverted execution context.
    function _decodeContextResult(bytes memory revertData)
        internal
        pure
        returns (bytes32 rollingHash, uint256 reentrantConsumed)
    {
        if (revertData.length < 68 || bytes4(revertData) != ContextResult.selector) {
            revert UnexpectedContextRevert(revertData);
        }
        assembly {
            let ptr := add(revertData, 36) // skip length word + selector
            rollingHash := mload(ptr)
            reentrantConsumed := mload(add(ptr, 32))
        }
    }

    /// @notice Content-addressed position key for a row of the unified reentrant table (L1's
    ///         `expectedL1toL2Hash`, L2's `expectedOutgoingHash` — same formula): the call's
    ///         identity hash (which already folds `isStatic` and the routed rollup) bound to the
    ///         live `_rollingHash` at the instant it fires. One comparison replaces the old
    ///         (hash, rollingHash, isStatic) triple.
    /// @param crossChainCallHash Identity hash of the reentrant cross-chain call.
    /// @param rollingHash Execution accumulator at the point the call is made.
    /// @return Lookup key for this call at this position. Calls that leave `_rollingHash` unchanged
    ///         (local writes, rolled-back frames) can repeat a key.
    function _computeExpectedL1toL2Hash(
        bytes32 crossChainCallHash,
        bytes32 rollingHash
    )
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encodePacked(crossChainCallHash, rollingHash));
    }

    // ──────────────────────────────────────────────
    //  Rolling hash helpers
    // ──────────────────────────────────────────────
    //
    // The entry-level `_rollingHash` accumulator is updated at six event points during
    // entry execution: at the start and end of each executed call, at the start and end of
    // each reentrant frame, when a reentrant call finds no matching row, and when a capped
    // call lacks dispatch gas. Each event has a distinct domain-byte tag,
    // so the same set of inputs can't collide across event types. The final value is checked
    // against `entry.rollingHash` at the end of execution.
    //
    // Valid proofs must exclude CALL_INSUFFICIENT_GAS and CALL_NOT_FOUND;
    // surviving failure markers make a valid expected rolling-hash check fail. Ordinary
    // enclosing reverts erase them; ContextResult transports them across deliberate spans.
    // Hash equality alone cannot enforce this external proof-policy requirement.
    //
    // No call/frame INDEX is folded in: `_rollingHash` is a chain (each fold depends on the
    // prior value), so order, count, and nesting are already bound by the chain + the tags. An
    // explicit index would be a deterministic `1,2,3,…` that adds no information — omitting it is
    // what lets a `revertNextNCalls` span be processed as a 0-based sub-slice without diverging
    // the hash from a continuous run.
    //
    // Static-call sub-hashes (`_rollingHashStaticResult`) use a simpler, untagged formula
    // because they're verified against `StaticExecutionEntry.rollingHash`, a separate accumulator
    // whose surrounding static-entry key already pins the entry/call/nesting context.
    //
    // These tags are protocol constants — a call executed on either chain MUST hash the same
    // way for the proof, so the "nested" wording here is the neutral rolling-hash frame
    // concept, NOT a direction (the directional naming lives in the per-side children).

    /// @notice Initializes `_rollingHash` to an entry's BEGIN seed — the ordered
    ///         `(rollupId, currentRoot)` state context closed with the entry's identity
    ///         (`proxyEntryHash` == its crossChainCallHash) — so the hash binds the entry's STARTING
    ///         STATE + identity, not just call results (nested frames inherit it transitively).
    /// @dev The one rolling-hash helper that names a per-side struct (L1 `RollupUpdate`); L2 has no
    ///      rollup updates, so it seeds with its own `EEZL2._seedRollingHash` — the same formula with
    ///      an empty update prefix. Updates are strictly-increasing-by-rollupId, so the fold is
    ///      deterministic.
    ///   seed         = keccak(…keccak(0, rollupId_1, currentRoot_1)…, rollupId_n, currentRoot_n)
    ///   _rollingHash = keccak(seed, proxyEntryHash)
    /// @param rollupUpdates Ordered rollup IDs and starting roots to bind into the seed.
    /// @param proxyEntryHash Inbound call identity, or zero for a pure-L2 transaction entry.
    function _rollingHashEntryBegin(RollupUpdate[] memory rollupUpdates, bytes32 proxyEntryHash) internal {
        if (_rollingHash != bytes32(0)) revert RollingHashNotCleared();

        bytes32 _rollupRootsHash;
        for (uint256 i = 0; i < rollupUpdates.length; i++) {
            _rollupRootsHash =
                keccak256(abi.encodePacked(_rollupRootsHash, rollupUpdates[i].rollupId, rollupUpdates[i].currentRoot));
        }
        _rollingHash = keccak256(abi.encodePacked(_rollupRootsHash, proxyEntryHash));
    }

    /// @notice Rejects calls that would re-enter this manager with a proxy's authorized identity.
    /// @param destination Local destination of the forwarded cross-chain call.
    function _validateCallDestination(address destination) internal view {
        if (destination == address(this)) revert EEZDestinationForbidden();
    }

    /// @notice Checks a conservative estimated budget before dispatching to a proxy.
    /// @dev callGas == 0 skips the check and forwards available gas, subject to EVM forwarding limits.
    ///      Called after encoding the payload and resolving the proxy. The estimate is conservative
    ///      and covers both hops (EEZ to proxy, proxy to target). It does not guarantee the call
    ///      completes; it makes sure the call is sent with its full cap when enough gas was supplied.
    /// @param callGas Requested whole proxy-call budget; zero bypasses the budget check.
    /// @param payloadLength Byte length of the already-encoded proxy forwarding payload.
    /// @param value Ether value forwarded, used to estimate transfer overhead.
    /// @return True if the cap is zero or gasleft() meets the estimated dispatch budget.
    function _hasEnoughCallGas(uint64 callGas, uint256 payloadLength, uint256 value) internal view returns (bool) {
        if (callGas == 0) return true;
        // Arithmetic is bounded by the uint64 cap and the allocated payload's EVM memory limits.
        unchecked {
            // Extra words allow for rounding, headers and scratch space in the proxy.
            uint256 words = payloadLength / 32 + 8;
            // Proxy copying: 3 gas/word; memory expansion: 3 gas/word + words²/512.
            // EEZ encoded the payload before this check, so its encoding cost is already paid.
            uint256 payloadCost = 6 * words + words * words / 512;
            // Fixed overhead plus two 9,000-gas transfers when sending ETH.
            uint256 budget = uint256(callGas) + ESTIMATED_FIXED_CALL_OVERHEAD + payloadCost + (value == 0 ? 0 : 18_000);
            // Approximate both EIP-150 margins with 64/62, rounded up.
            uint256 required = (budget * 64 + 61) / 62;
            return gasleft() >= required;
        }
    }

    /// @notice Folds a CALL_BEGIN event into `_rollingHash`, binding the call's IDENTITY
    ///         (`crossChainCallHash`) so the hash commits to which call ran, not just its result.
    /// @param crossChainCallHash Identity hash of the call whose execution is beginning.
    function _rollingHashCallBegin(bytes32 crossChainCallHash) internal {
        _rollingHash = keccak256(abi.encodePacked(_rollingHash, CALL_BEGIN, crossChainCallHash));
    }

    /// @notice Folds a CALL_END event into `_rollingHash`, including the call's observed
    ///         outcome (success flag + raw return/revert data).
    /// @param success Whether the executed call succeeded.
    /// @param retData Raw return data on success or revert data on failure.
    function _rollingHashCallEnd(bool success, bytes memory retData) internal {
        _rollingHash = keccak256(abi.encodePacked(_rollingHash, CALL_END, success, retData));
    }

    /// @notice Folds a NESTED_BEGIN event into `_rollingHash` (start of a reentrant frame), binding
    ///         the reentrant call's IDENTITY (`crossChainCallHash`).
    /// @param crossChainCallHash Identity hash of the reentrant call opening the nested frame.
    function _rollingHashNestedBegin(bytes32 crossChainCallHash) internal {
        _rollingHash = keccak256(abi.encodePacked(_rollingHash, NESTED_BEGIN, crossChainCallHash));
    }

    /// @notice Folds a NESTED_END event into `_rollingHash` (end of a reentrant frame).
    function _rollingHashNestedEnd() internal {
        _rollingHash = keccak256(abi.encodePacked(_rollingHash, NESTED_END));
    }

    /// @notice Appends CALL_NOT_FOUND (5) when a reentrant call has no matching expected entry.
    /// @dev Distinct from a normal empty return. Valid proofs must exclude this marker,
    ///      so the hash mismatch reverts the enclosing execution at validation.
    ///      Ordinary reverts erase it; ContextResult preserves it across deliberate rollback spans.
    /// @param crossChainCallHash Identity hash of the reentrant call with no matching expected row.
    function _rollingHashCallNotFound(bytes32 crossChainCallHash) internal {
        _rollingHash = keccak256(abi.encodePacked(_rollingHash, CALL_NOT_FOUND, crossChainCallHash));
    }

    /// @notice Appends CALL_INSUFFICIENT_GAS (6) when a call lacks gas and its local call array stops.
    /// @dev CALL_BEGIN already identifies the call. Valid proofs must exclude this marker,
    ///      so the hash mismatch reverts the enclosing execution at validation.
    ///      Ordinary reverts erase it; ContextResult preserves it across deliberate rollback spans.
    function _rollingHashCallInsufficientGas() internal {
        _rollingHash = keccak256(abi.encodePacked(_rollingHash, CALL_INSUFFICIENT_GAS));
    }

    /// @notice Folds a static sub-call result into a local accumulator. Pure: doesn't touch
    ///         `_rollingHash` because static sub-calls are verified against
    ///         `StaticExecutionEntry.rollingHash`, a separate per-static-entry accumulator.
    /// @dev The schema is untagged — the surrounding static-entry key already pins the
    ///      entry/call context that the tagged events disambiguate at entry level.
    /// @param prev Accumulator before this sub-call, or zero for the first result.
    /// @param success Whether the static sub-call succeeded.
    /// @param retData Raw return data on success or revert data on failure.
    /// @return Updated static-result accumulator.
    function _rollingHashStaticResult(bytes32 prev, bool success, bytes memory retData)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encodePacked(prev, success, retData));
    }
}
