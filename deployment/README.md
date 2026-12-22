# Deployment

Run from the repository root. Set the variables below; use **proxy addresses** in integrations.
`PRIVATE_KEY` must belong to the Rollup owner for registration, or the relevant ProxyAdmin
owner for upgrades. Remove `--broadcast` to simulate. Receipts: `broadcast/`.

## Cross-chain proxy implementation

All cross-chain proxies delegate to one `CrossChainProxy` contract, whose address is an immutable of
the EEZ and EEZL2 implementations. The deployment scripts deploy it first and print
`CROSS_CHAIN_PROXY_IMPLEMENTATION` / `L2_CROSS_CHAIN_PROXY_IMPLEMENTATION`. To upgrade every proxy,
deploy a new `CrossChainProxy`, pass it to a new EEZ or EEZL2 implementation, and upgrade to that.

## Cross-chain proxy bytecode

Each EEZ and EEZL2 implementation deploys its own `EEZCrossChainBeaconProxyBytecode` provider.
The manager executes CREATE2 and remains the deployer and authorized caller through upgrades.
The provider address and init-code hash are immutable and require no deployment arguments or storage slots.

The provider pins the `EEZCrossChainBeaconProxy` init code independently of local builds.
Changing the pinned bytes changes the hash and predicted addresses. Upgrade scripts reject
a hash mismatch. Use the manager’s `PROXY_INIT_CODE_HASH` for address prediction.

## Full deployment

L1: upgradeable EEZ + upgradeable Rollup + ECDSA proof system + registration (threshold 1).
`PROOF_OWNER` controls signer rotation; `PROOF_SIGNER` signs proofs. `VKEY` is nonzero
bytes32; `INITIAL_ROOT` is the bytes32 genesis root. Broadcast as `ROLLUP_OWNER`.

```bash
forge script deployment/Deploy.s.sol:DeployL1 \
  --rpc-url "$L1_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --sig 'run(address,address,address,address,address,address,bytes32,bytes32)' \
  "$RECOVERY_ADDRESS" "$EEZ_UPGRADE_OWNER" "$ROLLUP_OWNER" "$ROLLUP_UPGRADE_OWNER" \
  "$PROOF_OWNER" "$PROOF_SIGNER" "$VKEY" "$INITIAL_ROOT"

# L2: use the ROLLUP_ID printed by L1. EEZL2 is deployed behind a transparent upgradeable proxy.
forge script deployment/DeployL2.s.sol:DeployL2 \
  --rpc-url "$L2_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --sig 'run(uint64,address,bool,address,address)' "$ROLLUP_ID" "$SYSTEM_ADDRESS" "$USE_GAS_LEFT" "$L2_RECOVERY_ADDRESS" "$L2_UPGRADE_OWNER"
```

`L2_UPGRADE_OWNER` owns the L2 ProxyAdmin. Use the printed `EEZ_L2_PROXY` address in integrations.
The script also prints `EEZ_L2_IMPLEMENTATION` and `EEZ_L2_PROXY_ADMIN`.

`SYSTEM_ADDRESS` loads L2 execution tables and receives outgoing call value; `USE_GAS_LEFT` selects observed-gas hashing. `L2_RECOVERY_ADDRESS` is a separate nonzero immutable recipient for ETH swept from prefunded proxies. Set it to the system address explicitly if both recipients should coincide.

## Individual deployments

Use these instead of `DeployL1` for separate setup or additional rollups.

```bash
forge script deployment/Deploy.s.sol:DeployEEZ \
  --rpc-url "$L1_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --sig 'run(address,address)' "$RECOVERY_ADDRESS" "$EEZ_UPGRADE_OWNER"

forge script deployment/Deploy.s.sol:DeployProofSystem \
  --rpc-url "$L1_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --sig 'run(address,address)' "$PROOF_OWNER" "$PROOF_SIGNER"

# Deploy and initialize; registration is separate.
forge script deployment/Deploy.s.sol:DeployRollup \
  --rpc-url "$L1_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --sig 'run(address,address,address,uint256,address[],bytes32[])' \
  "$EEZ_PROXY" "$ROLLUP_OWNER" "$ROLLUP_UPGRADE_OWNER" "$THRESHOLD" "[$PROOF_SYSTEM]" "[$VKEY]"

forge script deployment/Deploy.s.sol:RegisterRollup \
  --rpc-url "$L1_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --sig 'run(address,address,bytes32)' "$EEZ_PROXY" "$ROLLUP_PROXY" "$INITIAL_ROOT"
```

For multiple proof systems, use parallel arrays: `"[$PS1,$PS2]"`, `"[$VK1,$VK2]"`.
`RollupDeployment.sol` is a Solidity helper for tests/devnets, not a CLI script.
[DeployBridge.s.sol](../script/DeployBridge.s.sol) CREATE2-deploys the implementation
and transparent proxy, setting its bridge admin atomically during construction.
`ConfigureBridge` then sets EEZ, counterpart and rollup ID once, as that admin.

The bridge admin is always the broadcasting wallet. Select the same wallet for
address prediction and deployment; there is no separate deployer/admin argument.
Prediction does not send transactions:

```bash
forge script script/DeployBridge.s.sol:BridgeComputeAddress --offline \
  --account deployer --sig 'run(bytes32,bytes32,address)' \
  "$IMPLEMENTATION_SALT" "$PROXY_SALT" "$UPGRADE_OWNER"
```

### Restrict incoming bridge messages to one rollup

The bridge admin can call `setAcceptedSourceRollupId(uint64)` to accept incoming
`receiveTokens` messages only from that EEZ rollup ID. Set the registered L2 ID
on the L1 bridge and `0` on the L2 bridge to accept L1. This is the immediate
source rollup, not the token's origin or an Ethereum chain ID. The counterpart
bridge's cross-chain proxy must still authenticate the call.

```bash
cast send "$BRIDGE_PROXY" 'setAcceptedSourceRollupId(uint64)' "$SOURCE_ROLLUP_ID" \
  --rpc-url "$RPC" --account bridge-admin
cast call "$BRIDGE_PROXY" 'acceptedSourceRollupId()(uint64)' --rpc-url "$RPC"
cast call "$BRIDGE_PROXY" 'sourceRollupSet()(bool)' --rpc-url "$RPC"
```

### Bridge Bash runner

Build the artifacts first, then use the Bash/cast runner. It uses `jq` for JSON;
it does not execute Python or Solidity deployment scripts.

```bash
forge build
bash deployment/deploy-bridge.sh chain.envtestnet              # read-only plan
bash deployment/deploy-bridge.sh chain.envtestnet --broadcast  # deploy + configure
```

With no filename, the runner loads `chain.env`. It reads `PK`/`SOURCE_PK` and RPC
endpoints there, discovers EEZ addresses and the L2 rollup ID from the composer
and contracts, and reads the owner of each EEZ proxy's ProxyAdmin. Those owners
become the corresponding bridge upgrade owners; the signer becomes bridge admin.
Existing env address hints are superseded by verified composer discovery.

Defaults: salt prefix `eez.bridge` (hashed with `.implementation.v1` and
`.proxy.v1`), receipt wait 120 seconds, run directory
`tmp/bridge-deploy/<env filename>`. Override with `--salt-prefix`, `--wait` or
`--run-dir`. `--upgrade-owner ADDRESS` optionally asserts that both discovered
owners equal that address. `--help` lists the options.

New transactions use EIP-1559: the node's priority fee and gas estimate are left
unchanged. `maxFeePerGas` is `(baseFee + priorityFee) + 10%`, rounded up to whole
wei, capped by `MAX_FEE_GWEI` (default 200). Saved EIP-1559 transactions must also
fit the current cap; saved legacy transactions are not automatically replaced.
Arachnid's fixed, pre-signed factory-bootstrap transaction remains unchanged.

The runner bootstraps missing Arachnid factories, deploys both implementations,
then both proxies, and calls the admin-only configuration once per bridge.
Equal proxy addresses use a zero counterpart; otherwise it links the two proxies.
Select each bridge's accepted source rollup afterward as described above; incoming
tokens and outbound transfers remain blocked until that admin call succeeds.
It saves signed transactions before sending and verifies receipt contents,
canonical inclusion, implementation/proxy bytecode and final configuration.
Keep the private run directory when rerunning: completed deployments are reused,
and pending submissions use the same signed transaction instead of a fresh nonce.
`result.json` records the final public addresses and configuration. No private key
is printed or saved in the journal. Bridge cross-chain transfers and explorer
source verification are separate checks.

For explorer verification, use `script/tools/verify-from-txs.sh` with each chain's
implementation and proxy deployment transaction hashes. Supply its Blockscout
backend with `-e`; `-n` identifies contracts without submitting verification.
Its `-m` Etherscan mode applies only to Ethereum mainnet.

## Upgrades

Check storage compatibility first. Deploy updated implementations, then upgrade using
the respective ProxyAdmin owner's key. `0x` means no migration call; do not reinitialize.
The scripts check unchanged recovery/EEZ addresses and EEZ's cross-chain proxy bytecode
hash. They do not validate storage layouts.

Pass the current `getCrossChainProxyImplementation()` as `CROSS_CHAIN_PROXY_IMPLEMENTATION`, or a newly
deployed `CrossChainProxy` to upgrade the proxies too.

```bash
forge create src/EEZ.sol:EEZ \
  --rpc-url "$L1_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --constructor-args "$RECOVERY_ADDRESS" "$CROSS_CHAIN_PROXY_IMPLEMENTATION"
forge create src/rollupContract/Rollup.sol:Rollup \
  --rpc-url "$L1_RPC" --private-key "$PRIVATE_KEY" --broadcast --constructor-args "$EEZ_PROXY"

forge script deployment/Upgrade.s.sol:UpgradeEEZ \
  --rpc-url "$L1_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --sig 'run(address,address,bytes)' "$EEZ_PROXY" "$NEW_EEZ_IMPLEMENTATION" 0x
forge script deployment/Upgrade.s.sol:UpgradeRollup \
  --rpc-url "$L1_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --sig 'run(address,address,bytes)' "$ROLLUP_PROXY" "$NEW_ROLLUP_IMPLEMENTATION" 0x
```

For L2, deploy the replacement with the same immutable configuration, then run as `L2_UPGRADE_OWNER`:

```bash
forge create src/L2/EEZL2.sol:EEZL2 \
  --rpc-url "$L2_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --constructor-args "$ROLLUP_ID" "$SYSTEM_ADDRESS" "$USE_GAS_LEFT" "$L2_RECOVERY_ADDRESS" "$L2_CROSS_CHAIN_PROXY_IMPLEMENTATION"
forge script deployment/Upgrade.s.sol:UpgradeEEZL2 \
  --rpc-url "$L2_RPC" --private-key "$PRIVATE_KEY" --broadcast \
  --sig 'run(address,address,bytes)' "$EEZ_L2_PROXY" "$NEW_EEZ_L2_IMPLEMENTATION" 0x
```

The L2 upgrade script checks the rollup ID, system address, gas mode, recovery recipient,
and cross-chain proxy bytecode hash. Storage compatibility still requires review.
Existing direct deployments cannot be converted in place; a new proxy has its own state
and deterministic cross-chain proxy addresses.

## Mainnet upgrade to 9744950

Run from the repository root. Replace the placeholders locally; no env file is needed.
The owner must control both ProxyAdmins and have gas funds on both chains.

```bash
bash deployment/upgrade-mainnet.sh \
  --l1-rpc '<Ethereum mainnet RPC>' \
  --l2-rpc '<L2 RPC for chain 696990>' \
  --l1-manager '<L1 manager proxy address>' \
  --l2-manager '<L2 manager proxy address>' \
  --owner '<ProxyAdmin owner address>'
```

This simulates only. To upgrade, stop composer submissions, drain pending work,
then rerun with `--broadcast --traffic-paused`. The runner privately prompts for
an **0x-prefixed private key**, or uses exported `UPGRADE_PRIVATE_KEY`.
Keep traffic paused until both upgrades verify. If interrupted, preserve and reuse
`tmp-mainnet-upgrade-9744950/`; inspect receipts before retrying.

## Signing keys

### Recommended: import into an encrypted keystore (non-interactive)

Inject secrets through your cloud secret manager; keep them out of source control and logs.

```bash
CAST_UNSAFE_PASSWORD="$KEYSTORE_PASSWORD" \
  cast wallet import deployer --private-key "$PRIVATE_KEY"
```

Then replace `--private-key "$PRIVATE_KEY"` in any command with:

```bash
--account deployer --password-file "$KEYSTORE_PASSWORD_FILE"
```

The file must contain the import password. Select the appropriate owner's account.
