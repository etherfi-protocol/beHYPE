# beHYPE OFT controls

These scripts upgrade the beHYPE bridge contracts on HyperEVM and Optimism to the controls in
`src/OFTControls.sol`, and prepare the transactions that cut off one chain in an incident. No script
here sends a transaction, except `DeployImpl.s.sol` when you pass `--broadcast`.

## Terms

- **Adapter**: `BeHYPEOFTAdapter` on HyperEVM. It holds the beHYPE that is locked while a copy exists
  on another chain.
- **OFT**: `BeHYPEOFT` on Optimism and Scroll. It mints when beHYPE arrives and burns when it leaves.
- **EID**: the LayerZero id of a chain. HyperEVM is 30367, Optimism 30111, Scroll 30214.
- **Lane**: the bridge path between two chains, named by the EID of the other chain.
- **Limit and window**: a lane passes at most `limit` beHYPE at once. Used capacity comes back at a
  steady rate over `window` seconds.
- **Aggregate inbound limit**: a second limit on the adapter that counts receipts from all lanes.
- **Escrow**: the Safe that receives a transfer addressed to a blocked account.

| Safe | Address | Signers |
|------|---------|---------|
| Guardian Safe, HyperEVM | `0x2fC76670da4A6788f51DA6642D57549032f61e7C` | 3 of 6 |
| Adapter owner Safe, HyperEVM | `0xf27128a5b064e8d97EDaa60D24bFa2FD1eeC26eB` | 4 of 7 |
| Owner Safe, Optimism | `0x764682c769CcB119349d92f1B63ee1c03d6AECFf` | 4 of 7 |
| Owner Safe, Scroll | `0x3cD08f51D0EA86ac93368DE31822117cd70CECA3` | 4 of 7 |

BeHYPETimelock owns the RoleRegistry, so it upgrades the adapter and sets its limits and roles. Its
delay is 1,800 seconds (30 minutes).

## Upgrade

### Prerequisites

- `HYPEREVM_RPC`, `OPTIMISM_RPC` and `SCROLL_RPC` set to private RPC URLs.
- `git submodule update --init --recursive`, `jq`, and Foundry.
- Limits in `config/oft-controls.json` that still fit current transfers. See "Current limits" below.
- A deployer account on HyperEVM that uses big blocks. Deploying the adapter needs about 5M gas and a
  small block holds 3M. Switch the account with the HyperCore action `evmUserModify` and
  `usingBigBlocks: true`, and switch it back afterwards.

### Config

`config/oft-controls.json` has one section for each upgraded chain.

| Field | Meaning |
|-------|---------|
| `lanes[].outbound`, `lanes[].inbound` | `limit` in wei and `window` in seconds, for each direction |
| `lanes[].closed` | `true` closes the lane: the batch sets no limit and the owner sets its peer to zero |
| `lanes[].uncontrolledSource` | Required for a lane to a chain outside this file. The build reads the token's supply there |
| `lanes[].composeGas` | Gas the source chain enforces for a delivery that carries a compose message |
| `aggregateInbound` | The adapter's aggregate inbound limit |
| `escrow`, `allowlistMode` | Both required. The mode is `Blacklist` or `Whitelist` |
| `grants`, `revokes` | Accounts per role. A role can have several holders |

`Blacklist` mode is on from the upgrade with an empty list, so it changes nothing for users until a
blacklister adds an account.

### Checks that stop a build

- An implementation's code differs from a local build of the commit you run from.
- A MESSAGE_OPERATOR holder has no code. `clear` and `burn` are permanent, so a Safe must hold the role.
- The batch would leave no account that can pause.
- An account already holds a list or message role and is not in the config.
- The escrow has no code on that chain, or is the OFT, the adapter or beHYPE.
- The mode is `Whitelist` and the whitelist is empty.
- An outbound limit is above the inbound limit on the other side of the lane.
- The aggregate inbound limit is below a lane's inbound limit.
- A window is zero or longer than 30 days, or a limit is below 1 beHYPE.
- A live peer has no lane in the config, or an open lane has no live peer. The build reads `peers` for
  EIDs 30100 to 30999, which takes about a minute.
- The supply on an `uncontrolledSource` chain is above the lane's inbound limit.
  `acceptSupplyAboveLimit: true` skips this check.
- The simulation fails, or a second build after it still has calls to send.

A build first deletes the bundles that an earlier run wrote for that chain, and writes new ones only
after the simulation passes.

### Steps

1. Run the storage check: `script/oft-controls/check-storage.sh`.
2. Check out the release commit and use it for every step below.
3. Deploy the HyperEVM implementations:
   `forge script script/oft-controls/DeployImpl.s.sol --rpc-url $HYPEREVM_RPC --ledger --sender <deployer> --broadcast --verify`.
4. Deploy the Optimism implementation with the same command and `--rpc-url $OPTIMISM_RPC`.
5. Look up both contracts on LayerZero Scan and list the undelivered messages. If one is larger than its
   lane's new inbound limit, deliver it before the upgrade.
6. Build the Optimism bundle:
   `OFT_IMPL=<address> forge script script/oft-controls/UpgradeBatch.s.sol --rpc-url $OPTIMISM_RPC`.
7. Build the HyperEVM bundles:
   `ADAPTER_IMPL=<address> BEHYPE_IMPL=<address> forge script script/oft-controls/UpgradeBatch.s.sol --rpc-url $HYPEREVM_RPC`.
8. Execute `hyperevm-timelock-schedule.json` from the guardian Safe. The files are in
   `output/oft-controls/`.
9. Collect the signatures for the last two bundles while the 30 minutes pass.
10. Execute `optimism-owner.json` from the Optimism owner Safe.
11. Execute `hyperevm-timelock-execute.json` from the guardian Safe.
12. If the build wrote `hyperevm-adapter-owner.json`, execute it from the adapter owner Safe.

Keep steps 10 and 11 close together. Between them HyperEVM still sends without an outbound limit, so a
transfer above Optimism's inbound limit waits on Optimism until the owner Safe raises that limit. The
Optimism owner Safe can do that at once; the same fix on HyperEVM waits for the timelock.

### Definition of done

- Building steps 6 and 7 again reports no calls and writes no bundle.
- `isLanePaused(eid)` answers on both contracts, and `allowlistMode()` returns 1.
- A small transfer lands in each direction between HyperEVM and Optimism.
- The guardian Safe and the Optimism owner Safe hold the pauser role on their chain.

## Scroll

Scroll is not part of this upgrade. Its OFT keeps one control, the whole-bridge pause (`pauseBridge`).

LayerZero refuses new sends to Scroll, and about 2.6 beHYPE is left there. The Scroll lane stays open on
HyperEVM so those holders can leave. Scroll has no outbound limit, so the lane's inbound limit on
HyperEVM must stay above the whole Scroll supply; the build checks this. Close the lane only after the
Scroll supply is zero.

## Limits and lists

### Current limits

Each limit is in beHYPE over a window of 86,400 seconds (24 hours).

| Path | Limit | Set on |
|------|-------|--------|
| Optimism to HyperEVM | 5,000 | Optimism outbound, HyperEVM inbound |
| HyperEVM to Optimism | 15,000 | HyperEVM outbound, Optimism inbound |
| HyperEVM and Scroll, each direction | 100 | HyperEVM only |
| All receipts on HyperEVM together | 5,100 | HyperEVM aggregate inbound |

The total is 100 above the Optimism lane, so holders on Scroll can still leave when Optimism has used its
whole limit. Used capacity refills steadily, so a lane that starts unused can pass close to twice its limit in
24 hours.

Basis, from the on-chain transfers of the 180 days from 2026-07-04 to 2026-12-31:

| Path | Largest single transfer | Largest total in 24 hours |
|------|-------------------------|---------------------------|
| Optimism to HyperEVM | 1,059 beHYPE | 1,880 beHYPE |
| HyperEVM to Optimism | 9,761 beHYPE | 9,832 beHYPE |

These limits would have refused none of those transfers. On 2026-12-31 the adapter held 52,163 beHYPE and
the Scroll supply was about 2.6 beHYPE.

A transfer above its lane's limit must be split, or the limit raised first. Raising a limit on HyperEVM
takes the 30 minute timelock delay.

### Rules

- A new limit applies to usage that has already decayed at the old rate. You do not need to call
  `checkpointRateLimits` first.
- Raise the receiving side of a lane before the sending side. When you lower a limit, lower the sending
  side first.
- A closed rate limit still passes messages with a zero amount. That is why `closed: true` also sets the
  peer to zero, which stops sends and receipts of any amount. Only the contract owner can set a peer, so
  on HyperEVM the adapter owner Safe gets its own bundle.
- Do not use address exemptions on the adapter. An exempt recipient skips the lane limit and the
  aggregate limit.
- The blacklist checks the sender and the recipient of a transfer. It does not check an account that
  moves tokens through an approval.
- The blacklist on the adapter covers the bridge only. beHYPE on HyperEVM has no blacklist.
- In `Whitelist` mode, whitelist the escrow too. Otherwise it cannot move what it receives.
- The `allowlist` field of the credit redirect must be set, and has no effect: each contract reads its
  own list.

## Incident: cut off one chain

Use this when you no longer trust a chain that beHYPE bridges to.

### Prepare the transactions

```sh
COMPROMISED_EID=30367 script/oft-controls/cut-off-chain.sh
```

The script reads each chain in `config/production.json`, finds the live lane to that EID, simulates every
transaction from its real sender, and writes the files to
`output/oft-controls/cut-off/<EID>/<chain>/`. It never sends anything. It skips what is already done. If a
chain needs attention, the script still finishes the others, names that chain in the summary and exits
with code 1.

### Steps

1. Send the pause on each chain, from whichever pauser is fastest:
   - a pauser key sends `to` and `data` from `1-pause-lane-tx.json`
   - a Safe that holds the pauser role executes `1-pause-lane-safe-<address>.json`
2. Check that `isLanePaused(eid)` is true on each chain. The lane now rejects sends and receipts,
   including messages that LayerZero has already verified.
3. Execute `2-block-libraries.json` from the LayerZero delegate Safe. LayerZero then accepts no new
   message for that lane. The delegate is the owner Safe on each chain.
4. If beHYPE may have been released wrongly on HyperEVM, stop redemptions too: a PROTOCOL_PAUSER holder
   calls `RoleRegistry.pauseProtocol()`. The bridge pause stops new beHYPE from being minted, but
   beHYPE holders can still redeem.
5. Later, when the lane will not come back, call `setPeer(eid, 0)` from the owner Safe.

If the summary says a chain has no lane pause yet, step 1 there is the whole-bridge pause in
`1-pause-bridge-tx.json`. It stops every lane of that chain. The library bundle still covers one lane.

If the summary says no pauser can send the pause, send native gas to a pauser key or use a Safe.

### What it does not cover

- Tokens that were already released or minted.
- Aggregate inbound capacity that the lane used up. It comes back over the window. To reset it sooner,
  BeHYPETimelock calls `setRateLimitStates`, which takes 30 minutes.
- Stakes that arrive through `L1BeHYPEOAppStaker`. It sends beHYPE back over the same lane, so
  `lzCompose` reverts while the lane is shut and the WHYPE stays in the staker. Retry `lzCompose` after
  the lane opens. If it never opens, the staker needs an upgrade to return the funds.
- The WHYPE bridge and the two staker contracts, which have their own LayerZero peers.

### Undo

1. Check that no message you want to reject is still waiting. A MESSAGE_OPERATOR can remove a verified
   message with `clear` or `burn`. After `nilify`, LayerZero can verify the same message again.
2. From the delegate Safe, set the libraries back to the values they had. All lanes use LayerZero's
   default today, which is address zero: `setSendLibrary(oapp, eid, 0)` and
   `setReceiveLibrary(oapp, eid, 0, 0)`.
3. Unpause the lane with `setLanePaused(eid, false)`, from the guardian Safe on HyperEVM or the owner
   Safe on Optimism.
4. If you called `pauseProtocol`, the guardian Safe calls `unpauseProtocol`.

## Revoke a pauser key

- **HyperEVM**: the guardian Safe calls `revokePauser(account)` on the adapter. There is no delay. The
  key can still call `RoleRegistry.pauseProtocol()` until BeHYPETimelock revokes PROTOCOL_PAUSER, so
  schedule that too.
- **Optimism and Scroll**: the owner Safe calls `setRole(account, 1, false)` on the OFT. There is no
  delay.

Check first that another pauser remains. Granting a new one on HyperEVM takes the 30 minute delay.

To give a revoked account the role back on HyperEVM, BeHYPETimelock makes two calls: `grantRole` on the
RoleRegistry and `restorePauser(account)` on the adapter. With only the first, the account still cannot
pause the adapter.
