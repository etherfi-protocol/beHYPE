// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {
    ILayerZeroEndpointV2,
    MessagingFee,
    MessagingReceipt,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {SendParam, OFTReceipt} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {BeHYPE} from "src/BeHYPE.sol";
import {BeHYPEOFT} from "src/BeHYPEOFT.sol";
import {BeHYPEOFTAdapter} from "src/BeHYPEOFTAdapter.sol";
import {IRoleRegistry} from "src/interfaces/IRoleRegistry.sol";
import {OFTControls} from "src/OFTControls.sol";
import {LanePause} from "src/LanePause.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {CutOffChain} from "script/oft-controls/CutOffChain.s.sol";
import {UpgradeBatch} from "script/oft-controls/UpgradeBatch.s.sol";
import {OFTControlsBatchBuilder} from "script/oft-controls/OFTControlsBatchBuilder.sol";

interface IEndpointExtras {
    function delegates(address oapp) external view returns (address);
}

contract ForkCutOffChain is CutOffChain {
    function _root() internal pure override returns (string memory) {
        return "cache/oft-controls-test/fork/";
    }
}

/// @dev Calls the endpoint as LayerZero's executor does, with a fixed gas limit. With `isolate` on,
/// each call from the test is its own transaction, so every account and slot starts cold.
contract GasProbe {
    function deliver(address endpoint, bytes calldata data, uint256 limit)
        external
        returns (bool ok, uint256 used)
    {
        uint256 start = gasleft();
        (ok,) = endpoint.call{gas: limit}(data);
        used = start - gasleft();
    }
}

/**
 * @dev Fork tests for the OFT controls upgrade through the real authority path: the HyperEVM batch
 * goes through BeHYPETimelock (guardian Safe schedules, 1,800 s wait, guardian Safe executes), the
 * OP upgrade through the OFT owner Safe. Both use the calls UpgradeBatch.s.sol builds. The tests
 * write only to cache/.
 *
 * HYPEREVM_RPC defaults to the public HyperEVM RPC; the test pins a big block (30M gas) because
 * small blocks cap gas at 3M. OPTIMISM_RPC must be set or the OP test is skipped. Run each chain
 * with `--network ethereum`: in Optimism mode forge 1.8.3 reverts a call pranked as the receive
 * library with no data. The public HyperEVM RPC rate-limits, so throttle and retry:
 *
 *   forge test --match-test test_HyperEVM --network ethereum \
 *     --rpc-url https://rpc.hyperliquid.xyz/evm --fork-block-number 54519372 \
 *     --fork-retries 15 --fork-retry-backoff 5000 --compute-units-per-second 25
 *   OPTIMISM_RPC=<rpc> forge test --match-test test_Optimism --network ethereum --rpc-url <rpc>
 */
contract OFTControlsUpgradeForkTest is Test {
    address internal constant ADAPTER = 0x637De4A55cdD37700F9B54451B709b01040D48dF;
    address internal constant TOKEN = 0xd8FC8F0b03eBA61F64D08B0bef69d80916E5DdA9;
    address internal constant ROLE_REGISTRY = 0x90102473a816A01A9fB0809F2289438B2e294F76;
    address internal constant TIMELOCK = 0xA24aF73EaDD17997EeEdbEd36672e996544D2DE4;
    address internal constant GUARDIAN_SAFE = 0x2fC76670da4A6788f51DA6642D57549032f61e7C;
    address internal constant HYPE_OWNER_SAFE = 0xf27128a5b064e8d97EDaa60D24bFa2FD1eeC26eB;
    address internal constant OP_OFT = 0xA519AfBc91986c0e7501d7e34968FEE51CD901aC;
    address internal constant OP_OWNER_SAFE = 0x764682c769CcB119349d92f1B63ee1c03d6AECFf;
    address internal constant PAUSER_EOA = 0x9AF1298993DC1f397973C62A5D47a284CF76844D;
    address internal constant REVOKED_PAUSER_EOA = 0xb700d555DDcB806634617f861f01fE8F47aA33Ef;
    address internal constant LISTER = address(0xF002);
    uint32 internal constant HYPE_EID = 30367;
    uint32 internal constant OP_EID = 30111;
    uint32 internal constant SCROLL_EID = 30214;
    uint256 internal constant HYPE_BLOCK = 54_519_372;
    uint256 internal constant OP_BLOCK = 161_142_033;
    bytes32 internal constant IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant NIL_PAYLOAD_HASH = bytes32(type(uint256).max);

    UpgradeBatch internal batch;
    string internal cfg;
    address internal holder = makeAddr("fork holder");
    address internal recipient = makeAddr("fork recipient");

    // ---------------------------------------------------------------------------------------------
    // HyperEVM: adapter and native token through BeHYPETimelock
    // ---------------------------------------------------------------------------------------------

    function test_HyperEVM_TimelockUpgradeKeepsStateAndControlsWork() external {
        vm.createSelectFork(
            vm.envOr("HYPEREVM_RPC", string("https://rpc.hyperliquid.xyz/evm")), HYPE_BLOCK
        );
        _setUpBatch();
        bytes32 before = _fingerprint(ADAPTER);
        bytes32[3] memory tokenSlots = _tokenSlots();
        assertEq(vm.load(ADAPTER, bytes32(0)), bytes32(uint256(uint160(ROLE_REGISTRY))));
        _assertNamespacesEmpty(ADAPTER);
        _assertNamespacesEmpty(TOKEN);
        _assertScrollSendUnsupported(ADAPTER);

        address endpoint = address(BeHYPEOFTAdapter(ADAPTER).endpoint());
        address adapterImpl = address(new BeHYPEOFTAdapter(TOKEN, endpoint));
        address tokenImpl = address(new BeHYPE());
        assertLt(adapterImpl.code.length, 24_576);

        OFTControlsBatchBuilder.HyperEVMPlan memory plan =
            batch.buildHyperEVM(cfg, adapterImpl, tokenImpl);
        assertEq(plan.calls.length, 11, "2 upgrades, setOFTAdapter, 4 grants, 1 revoke, 3 config");
        assertEq(plan.ownerCalls.length, 0, "no closed lanes");
        assertEq(plan.delay, 1800);
        _scheduleWaitExecute(plan);
        OFTControlsBatchBuilder.HyperEVMPlan memory again =
            batch.buildHyperEVM(cfg, adapterImpl, tokenImpl);
        assertEq(again.calls.length, 0, "second build is empty");

        assertEq(vm.load(ADAPTER, IMPL_SLOT), bytes32(uint256(uint160(adapterImpl))));
        assertEq(vm.load(TOKEN, IMPL_SLOT), bytes32(uint256(uint160(tokenImpl))));
        assertEq(vm.load(ADAPTER, bytes32(0)), bytes32(uint256(uint160(ROLE_REGISTRY))));
        assertEq(_fingerprint(ADAPTER), before, "adapter and token state survive");
        bytes32[3] memory tokenSlotsAfter = _tokenSlots();
        for (uint256 i = 0; i < 3; ++i) {
            assertEq(tokenSlotsAfter[i], tokenSlots[i]);
        }

        _hyperEVMControls();
    }

    function _hyperEVMControls() internal {
        uint256 s = vm.snapshotState();
        _everyLiveLaneWorks(ADAPTER, OP_EID, SCROLL_EID);
        _assertScrollSendUnsupported(ADAPTER);
        _revert(s);
        _unconfiguredLaneReverts(ADAPTER, HYPE_OWNER_SAFE);
        _revert(s);
        _escrowAndBlacklist(ADAPTER, OP_EID, GUARDIAN_SAFE);
        _revert(s);
        _laneLimits(ADAPTER, OP_EID);
        _revert(s);
        _aggregateInbound();
        _revert(s);
        _lanePause(ADAPTER, OP_EID, GUARDIAN_SAFE);
        _revert(s);
        _messageOperations(ADAPTER, OP_EID, GUARDIAN_SAFE);
        _revert(s);
        _cutOff(ADAPTER, OP_EID);
        _revert(s);
        _revokeAndRestorePauser();
        _revert(s);
        _globalPauseAndMintGate();
    }

    function _scheduleWaitExecute(OFTControlsBatchBuilder.HyperEVMPlan memory plan) internal {
        (bytes memory schedule, bytes memory execute) = batch.timelockPayloads(plan);
        vm.prank(GUARDIAN_SAFE);
        (bool ok,) = TIMELOCK.call(schedule);
        assertTrue(ok, "guardian Safe schedules");
        vm.prank(GUARDIAN_SAFE);
        (ok,) = TIMELOCK.call(execute);
        assertFalse(ok, "execute before the delay reverts");
        vm.warp(vm.getBlockTimestamp() + plan.delay);
        vm.prank(GUARDIAN_SAFE);
        (ok,) = TIMELOCK.call(execute);
        assertTrue(ok, "guardian Safe executes after 1,800 s");
    }

    /// @dev Lane limits are 5,000 (OP) and 100 (Scroll); the aggregate inbound limit is 5,050.
    function _aggregateInbound() internal {
        _deliverOk(ADAPTER, OP_EID, recipient, 5_000 ether);
        bytes memory reason = _deliverReason(ADAPTER, SCROLL_EID, recipient, 100 ether);
        assertEq(
            reason,
            abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 50 ether, 100 ether)
        );
        _deliverOk(ADAPTER, SCROLL_EID, recipient, 50 ether);
        assertEq(IERC20Metadata(TOKEN).balanceOf(recipient), 5_050 ether);
    }

    /// @dev The guardian Safe revokes the live pauser EOA on the adapter at once; BeHYPETimelock
    /// restores it. The RoleRegistry keeps the role throughout.
    function _revokeAndRestorePauser() internal {
        BeHYPEOFTAdapter adapter = BeHYPEOFTAdapter(ADAPTER);
        bytes32 pauserRole = IRoleRegistry(ROLE_REGISTRY).PROTOCOL_PAUSER();
        vm.prank(GUARDIAN_SAFE);
        adapter.revokePauser(PAUSER_EOA);
        vm.startPrank(PAUSER_EOA);
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.pauseBridge();
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.setLanePaused(OP_EID, true);
        vm.stopPrank();
        assertTrue(IRoleRegistry(ROLE_REGISTRY).hasRole(pauserRole, PAUSER_EOA));
        _deliverOk(ADAPTER, OP_EID, recipient, 1 ether);

        vm.expectRevert(IRoleRegistry.OnlyProtocolUpgrader.selector);
        vm.prank(GUARDIAN_SAFE);
        adapter.restorePauser(PAUSER_EOA);
        vm.prank(TIMELOCK);
        adapter.restorePauser(PAUSER_EOA);
        vm.prank(PAUSER_EOA);
        adapter.pauseBridge();
        assertTrue(adapter.paused());
    }

    function _globalPauseAndMintGate() internal {
        BeHYPEOFTAdapter adapter = BeHYPEOFTAdapter(ADAPTER);
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        vm.prank(REVOKED_PAUSER_EOA);
        adapter.pauseBridge();
        vm.prank(PAUSER_EOA);
        adapter.pauseBridge();
        _expectSendRevert(ADAPTER, OP_EID, bytes4(keccak256("EnforcedPause()")));
        address stakingCore = BeHYPE(TOKEN).stakingCore();
        vm.expectRevert(BeHYPE.BridgePaused.selector);
        vm.prank(stakingCore);
        BeHYPE(TOKEN).mint(recipient, 1 ether);

        vm.prank(GUARDIAN_SAFE);
        adapter.unpauseBridge();
        vm.prank(stakingCore);
        BeHYPE(TOKEN).mint(recipient, 1 ether);
        assertEq(IERC20Metadata(TOKEN).balanceOf(recipient), 1 ether);
    }

    /// forge-config: default.isolate = true
    function test_HyperEVM_DeliveryGasFitsEnforcedOptions() external {
        vm.createSelectFork(
            vm.envOr("HYPEREVM_RPC", string("https://rpc.hyperliquid.xyz/evm")), HYPE_BLOCK
        );
        _setUpBatch();
        address endpoint = address(BeHYPEOFTAdapter(ADAPTER).endpoint());
        address adapterImpl = address(new BeHYPEOFTAdapter(TOKEN, endpoint));
        batch.simulateHyperEVM(batch.buildHyperEVM(cfg, adapterImpl, address(new BeHYPE())));
        _deliveryGas(ADAPTER, OP_EID, GUARDIAN_SAFE, 200_000);
    }

    // ---------------------------------------------------------------------------------------------
    // Optimism: OFT through its owner Safe
    // ---------------------------------------------------------------------------------------------

    function test_Optimism_OwnerSafeUpgradeKeepsStateAndControlsWork() external {
        string memory rpc = vm.envOr("OPTIMISM_RPC", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc, OP_BLOCK);
        _setUpBatch();
        bytes32 before = _fingerprint(OP_OFT);
        _assertNamespacesEmpty(OP_OFT);
        for (uint256 slot = 0; slot < 3; ++slot) {
            assertEq(vm.load(OP_OFT, bytes32(slot)), bytes32(0));
        }

        address impl = address(new BeHYPEOFT(address(BeHYPEOFT(OP_OFT).endpoint())));
        assertLt(impl.code.length, 24_576);
        (OFTControlsBatchBuilder.Call[] memory calls, address owner) =
            batch.buildOptimism(cfg, impl);
        assertEq(owner, OP_OWNER_SAFE);
        assertEq(calls.length, 9, "upgrade, 4 grants, limits, redirect, mode, compose gas");
        batch.runAs(OP_OWNER_SAFE, calls);
        (OFTControlsBatchBuilder.Call[] memory again,) = batch.buildOptimism(cfg, impl);
        assertEq(again.length, 0, "second build is empty");

        assertEq(vm.load(OP_OFT, IMPL_SLOT), bytes32(uint256(uint160(impl))));
        assertEq(_fingerprint(OP_OFT), before, "OFT state survives");
        assertEq(
            BeHYPEOFT(OP_OFT).enforcedOptions(HYPE_EID, 2),
            hex"00030100110100000000000000000000000000030d40",
            "200,000 gas for a compose delivery to HyperEVM"
        );
        for (uint256 slot = 0; slot < 3; ++slot) {
            assertEq(vm.load(OP_OFT, bytes32(slot)), bytes32(0));
        }

        uint256 s = vm.snapshotState();
        _everyLiveLaneWorks(OP_OFT, HYPE_EID, 0);
        _revert(s);
        _unconfiguredLaneReverts(OP_OFT, OP_OWNER_SAFE);
        _revert(s);
        _escrowAndBlacklist(OP_OFT, HYPE_EID, OP_OWNER_SAFE);
        _revert(s);
        _laneLimits(OP_OFT, HYPE_EID);
        _revert(s);
        _lanePause(OP_OFT, HYPE_EID, _opUnpauser());
        _revert(s);
        _messageOperations(OP_OFT, HYPE_EID, OP_OWNER_SAFE);
        _revert(s);
        _cutOff(OP_OFT, HYPE_EID);
    }

    /// forge-config: default.isolate = true
    function test_Optimism_DeliveryGasFitsEnforcedOptions() external {
        string memory rpc = vm.envOr("OPTIMISM_RPC", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc, OP_BLOCK);
        _setUpBatch();
        address impl = address(new BeHYPEOFT(address(BeHYPEOFT(OP_OFT).endpoint())));
        (OFTControlsBatchBuilder.Call[] memory calls,) = batch.buildOptimism(cfg, impl);
        batch.runAs(OP_OWNER_SAFE, calls);
        _deliveryGas(OP_OFT, HYPE_EID, OP_OWNER_SAFE, 170_000);
    }

    // ---------------------------------------------------------------------------------------------
    // Controls shared by both chains
    // ---------------------------------------------------------------------------------------------

    /// @dev Right after the upgrade step, every live lane (nonzero peer) works, so the batch
    /// configured each LayerZero rate limit id. `scroll` is 0 when the app has no Scroll lane.
    /// LayerZero's executor no longer serves Scroll (see _assertScrollSendUnsupported), so the
    /// Scroll lane is checked on receive only.
    function _everyLiveLaneWorks(address app, uint32 lane, uint32 scroll) internal {
        assertNotEq(OFTControlsApp(app).peers(lane), bytes32(0));
        _sendAndDeliver(app, lane);
        if (scroll == 0) return;
        assertNotEq(OFTControlsApp(app).peers(scroll), bytes32(0));
        IERC20Metadata token = IERC20Metadata(OFTControlsApp(app).token());
        uint256 received = token.balanceOf(recipient);
        _deliverOk(app, scroll, recipient, 1 ether);
        assertEq(token.balanceOf(recipient), received + 1 ether);
    }

    /// @dev Sends to Scroll fail at the live executor before and after the upgrade.
    function _assertScrollSendUnsupported(address app) internal {
        SendParam memory params = _sendParam(SCROLL_EID, 1 ether);
        (bool ok, bytes memory reason) =
            app.staticcall(abi.encodeCall(OFTControlsApp.quoteSend, (params, false)));
        assertFalse(ok);
        assertEq(reason, abi.encodeWithSignature("Executor_EidNotSupported(uint32)", SCROLL_EID));
    }

    /// @dev A lane the batch did not configure stays closed: LayerZero blocks an inactive id.
    function _unconfiguredLaneReverts(address app, address owner) internal {
        uint32 eid = 30101;
        assertEq(OFTControlsApp(app).peers(eid), bytes32(0));
        vm.prank(owner);
        OFTControlsApp(app).setPeer(eid, bytes32(uint256(uint160(makeAddr("unconfigured")))));
        _fund(app, holder, 10 ether);
        bytes memory blocked =
            abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 0, 1 ether);
        // `_debit` runs the rate limit before the endpoint charges a fee, so no quote is needed.
        vm.expectRevert(blocked);
        vm.prank(holder);
        OFTControlsApp(app).send(_sendParam(eid, 1 ether), MessagingFee(0, 0), holder);
        assertEq(_deliverReason(app, eid, recipient, 1 ether), blocked);
    }

    /// @dev quoteSend and send through the real endpoint, then a delivery through
    /// EndpointV2.lzReceive.
    function _sendAndDeliver(address app, uint32 eid) internal {
        IERC20Metadata token = IERC20Metadata(OFTControlsApp(app).token());
        uint256 received = token.balanceOf(recipient);
        SendParam memory params = _sendParam(eid, 1 ether);
        MessagingFee memory fee = OFTControlsApp(app).quoteSend(params, false);
        assertGt(fee.nativeFee, 0);
        _fund(app, holder, 10 ether);
        uint256 balance = token.balanceOf(holder);
        vm.prank(holder);
        (MessagingReceipt memory receipt, OFTReceipt memory oftReceipt) =
            OFTControlsApp(app).send{value: fee.nativeFee}(params, fee, holder);
        assertNotEq(receipt.guid, bytes32(0));
        assertEq(oftReceipt.amountSentLD, 1 ether);
        assertEq(token.balanceOf(holder), balance - 1 ether);

        _deliverOk(app, eid, recipient, 2 ether);
        assertEq(token.balanceOf(recipient), received + 2 ether);
    }

    function _escrowAndBlacklist(address app, uint32 eid, address escrow) internal {
        OFTControls control = OFTControls(app);
        assertEq(uint8(control.allowlistMode()), uint8(IAllowlist.AllowlistMode.Blacklist));
        assertEq(control.creditRedirectConfig().escrow, escrow);
        assertEq(control.creditRedirectConfig().allowlist, app);
        IERC20Metadata token = IERC20Metadata(OFTControlsApp(app).token());
        _fund(app, holder, 10 ether);
        vm.startPrank(LISTER);
        control.setBlacklisted(_params(holder));
        control.setBlacklisted(_params(recipient));
        vm.stopPrank();
        _expectSendRevert(app, eid, IAllowlist.NotAllowlisted.selector);

        uint256 escrowBefore = token.balanceOf(escrow);
        _deliverOk(app, eid, recipient, 3 ether);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(token.balanceOf(escrow), escrowBefore + 3 ether);
    }

    function _laneLimits(address app, uint32 eid) internal {
        IRateLimiter.RateLimit memory limit = OFTControls(app).rateLimits(eid);
        assertEq(limit.inboundLimit, 5_000 ether);
        assertEq(limit.outboundLimit, 5_000 ether);
        bytes memory reason = _deliverReason(app, eid, recipient, 5_001 ether);
        assertEq(
            reason,
            abi.encodeWithSelector(
                IRateLimiter.RateLimitExceeded.selector, 5_000 ether, 5_001 ether
            )
        );

        _fund(app, holder, 6_000 ether);
        SendParam memory params = _sendParam(eid, 5_001 ether);
        MessagingFee memory fee = OFTControlsApp(app).quoteSend(params, false);
        vm.expectRevert(
            abi.encodeWithSelector(
                IRateLimiter.RateLimitExceeded.selector, 5_000 ether, 5_001 ether
            )
        );
        vm.prank(holder);
        OFTControlsApp(app).send{value: fee.nativeFee}(params, fee, holder);
    }

    function _lanePause(address app, uint32 eid, address unpauser) internal {
        OFTControls control = OFTControls(app);
        _fund(app, holder, 10 ether);
        vm.prank(PAUSER_EOA);
        control.setLanePaused(eid, true);
        _expectSendRevert(app, eid, LanePause.LanePaused.selector);
        bytes memory reason = _deliverReason(app, eid, recipient, 1 ether);
        assertEq(reason, abi.encodeWithSelector(LanePause.LanePaused.selector, eid));
        vm.prank(unpauser);
        control.setLanePaused(eid, false);
        _deliverOk(app, eid, recipient, 1 ether);
    }

    /// @dev Each delivery must fit 80% of the lzReceive gas the source chain enforces: 170,000 for
    /// a plain transfer and `composeGas` for one with a compose message.
    function _deliveryGas(address app, uint32 eid, address escrow, uint256 composeGas) internal {
        IERC20Metadata token = IERC20Metadata(OFTControlsApp(app).token());
        assertEq(token.balanceOf(recipient), 0);
        deal(address(token), escrow, 0);
        vm.prank(LISTER);
        OFTControls(app).setBlacklisted(_params(holder));

        bytes memory compose = abi.encodePacked(bytes32(uint256(1)), new bytes(256));
        uint256 s = vm.snapshotState();
        _measure(app, eid, recipient, "", 170_000, "new recipient");
        _revert(s);
        _measure(app, eid, holder, "", 170_000, "redirect to an empty escrow");
        assertEq(token.balanceOf(escrow), 1 ether);
        _revert(s);
        _measure(app, eid, recipient, compose, composeGas, "new recipient with compose");
        _revert(s);
        _measure(app, eid, holder, compose, composeGas, "redirect with compose");
        assertEq(token.balanceOf(escrow), 1 ether);
    }

    function _measure(
        address app,
        uint32 eid,
        address to,
        bytes memory compose,
        uint256 enforcedGas,
        string memory label
    ) internal {
        ILayerZeroEndpointV2 ep = ILayerZeroEndpointV2(OFTControlsApp(app).endpoint());
        bytes32 sender = OFTControlsApp(app).peers(eid);
        Origin memory origin = Origin(eid, sender, ep.inboundNonce(app, eid, sender) + 1);
        (bytes32 guid, bytes memory message) = _packet(origin.nonce, to, 1 ether);
        message = abi.encodePacked(message, compose);
        _verify(app, origin, keccak256(abi.encodePacked(guid, message)));
        bytes memory data = abi.encodeCall(ep.lzReceive, (origin, app, guid, message, ""));
        (bool ok, uint256 used) = new GasProbe().deliver(address(ep), data, enforcedGas * 80 / 100);
        assertTrue(ok, label);
        emit log_named_uint(label, used);
    }

    /// @dev Runs the cut-off script's simulation, then checks both directions at the real endpoint.
    function _cutOff(address app, uint32 eid) internal {
        _fund(app, holder, 10 ether);
        SendParam memory params = _sendParam(eid, 1 ether);
        MessagingFee memory fee = OFTControlsApp(app).quoteSend(params, false);
        ILayerZeroEndpointV2 ep = ILayerZeroEndpointV2(OFTControlsApp(app).endpoint());
        (address oldLib,) = ep.getReceiveLibrary(app, eid);
        bytes32 sender = OFTControlsApp(app).peers(eid);
        Origin memory origin = Origin(eid, sender, ep.inboundNonce(app, eid, sender) + 1);
        (bytes32 guid, bytes memory message) = _packet(origin.nonce, recipient, 1 ether);
        _verify(app, origin, keccak256(abi.encodePacked(guid, message)));

        new ForkCutOffChain().cutOff("fork", app, eid);

        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, eid));
        vm.prank(holder);
        OFTControlsApp(app).send{value: fee.nativeFee}(params, fee, holder);
        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, eid));
        ep.lzReceive(origin, app, guid, message, "");
        ++origin.nonce;
        vm.expectRevert(abi.encodeWithSignature("LZ_InvalidReceiveLibrary()"));
        vm.prank(oldLib);
        ep.verify(origin, app, guid);
    }

    /// @dev Builds real packet state at the endpoint (verified as the receive library), then runs
    /// clear, burn and nilify through the role-gated wrappers.
    function _messageOperations(address app, uint32 eid, address operator) internal {
        OFTControls control = OFTControls(app);
        ILayerZeroEndpointV2 ep = ILayerZeroEndpointV2(OFTControlsApp(app).endpoint());
        bytes32 sender = OFTControlsApp(app).peers(eid);
        uint64 n = ep.inboundNonce(app, eid, sender) + 1;
        _expectUnauthorized(control, Origin(eid, sender, n));

        (bytes32 guidA, bytes memory msgA) = _packet(n, recipient, 1 ether);
        (bytes32 guidB, bytes memory msgB) = _packet(n + 1, recipient, 1 ether);
        _verify(app, Origin(eid, sender, n), keccak256(abi.encodePacked(guidA, msgA)));
        _verify(app, Origin(eid, sender, n + 1), keccak256(abi.encodePacked(guidB, msgB)));

        vm.startPrank(operator);
        control.clear(Origin(eid, sender, n + 1), guidB, msgB);
        assertEq(
            ep.inboundPayloadHash(app, eid, sender, n + 1), bytes32(0), "clear removed the payload"
        );
        assertEq(ep.lazyInboundNonce(app, eid, sender), n + 1);
        control.burn(Origin(eid, sender, n), keccak256(abi.encodePacked(guidA, msgA)));
        assertEq(ep.inboundPayloadHash(app, eid, sender, n), bytes32(0), "burn removed it");

        (bytes32 guidC, bytes memory msgC) = _packet(n + 2, recipient, 1 ether);
        bytes32 hashC = keccak256(abi.encodePacked(guidC, msgC));
        vm.stopPrank();
        _verify(app, Origin(eid, sender, n + 2), hashC);
        vm.startPrank(operator);
        control.nilify(Origin(eid, sender, n + 2), hashC);
        assertEq(
            ep.inboundPayloadHash(app, eid, sender, n + 2), NIL_PAYLOAD_HASH, "nilify marked it nil"
        );
        vm.stopPrank();
        assertEq(
            IERC20Metadata(OFTControlsApp(app).token()).balanceOf(recipient), 0, "nothing credited"
        );
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _setUpBatch() internal {
        cfg = vm.readFile("test/fork/oft-controls.fork.json");
        batch = new UpgradeBatch();
        vm.deal(holder, 10 ether);
    }

    function _revert(uint256 snapshot) internal {
        assertTrue(vm.revertToState(snapshot));
    }

    function _opUnpauser() internal view returns (address) {
        address[] memory holders = BeHYPEOFT(OP_OFT).roleHolders(2);
        assertGt(holders.length, 0, "OP OFT has an unpauser");
        return holders[0];
    }

    function _fund(address app, address account, uint256 amount) internal {
        address token = OFTControlsApp(app).token();
        deal(token, account, amount, app == OP_OFT);
        if (app == ADAPTER) {
            vm.prank(account);
            assertTrue(IERC20Metadata(token).approve(app, type(uint256).max));
        }
    }

    function _sendParam(uint32 eid, uint256 amount) internal view returns (SendParam memory) {
        return SendParam(eid, bytes32(uint256(uint160(holder))), amount, amount, "", "", "");
    }

    function _expectSendRevert(address app, uint32 eid, bytes4 selector) internal {
        SendParam memory params = _sendParam(eid, 1 ether);
        MessagingFee memory fee = OFTControlsApp(app).quoteSend(params, false);
        vm.prank(holder);
        (bool ok, bytes memory reason) = app.call{value: fee.nativeFee}(
            abi.encodeCall(OFTControlsApp.send, (params, fee, holder))
        );
        assertFalse(ok);
        assertEq(bytes4(reason), selector);
    }

    function _expectUnauthorized(OFTControls control, Origin memory origin) internal {
        vm.startPrank(LISTER);
        vm.expectRevert();
        control.clear(origin, bytes32(0), "");
        vm.expectRevert();
        control.nilify(origin, bytes32(0));
        vm.expectRevert();
        control.burn(origin, bytes32(0));
        vm.stopPrank();
    }

    function _packet(uint64 nonce, address to, uint256 amount)
        internal
        pure
        returns (bytes32 guid, bytes memory message)
    {
        guid = keccak256(abi.encode("fork packet", nonce));
        message = abi.encodePacked(bytes32(uint256(uint160(to))), uint64(amount / 1e12));
    }

    /// @dev Verifies a payload as the OApp's current receive library, as a DVN quorum would.
    function _verify(address app, Origin memory origin, bytes32 payloadHash) internal {
        ILayerZeroEndpointV2 ep = ILayerZeroEndpointV2(OFTControlsApp(app).endpoint());
        (address lib,) = ep.getReceiveLibrary(app, origin.srcEid);
        vm.prank(lib);
        ep.verify(origin, app, payloadHash);
    }

    function _deliverReason(address app, uint32 eid, address to, uint256 amount)
        internal
        returns (bytes memory reason)
    {
        ILayerZeroEndpointV2 ep = ILayerZeroEndpointV2(OFTControlsApp(app).endpoint());
        bytes32 sender = OFTControlsApp(app).peers(eid);
        uint64 nonce = ep.inboundNonce(app, eid, sender) + 1;
        (bytes32 guid, bytes memory message) = _packet(nonce, to, amount);
        Origin memory origin = Origin(eid, sender, nonce);
        _verify(app, origin, keccak256(abi.encodePacked(guid, message)));
        bool ok;
        (ok, reason) =
            address(ep).call(abi.encodeCall(ep.lzReceive, (origin, app, guid, message, "")));
        if (ok) reason = "";
    }

    function _deliverOk(address app, uint32 eid, address to, uint256 amount) internal {
        bytes memory reason = _deliverReason(app, eid, to, amount);
        assertEq(reason.length, 0, "delivery through EndpointV2.lzReceive succeeds");
    }

    function _params(address account)
        internal
        pure
        returns (IAllowlist.SetAllowlistParam[] memory p)
    {
        p = new IAllowlist.SetAllowlistParam[](1);
        p[0] = IAllowlist.SetAllowlistParam(account, true);
    }

    function _tokenSlots() internal view returns (bytes32[3] memory slots) {
        for (uint256 i = 0; i < 3; ++i) {
            slots[i] = vm.load(TOKEN, bytes32(i));
        }
        assertNotEq(slots[0], bytes32(0), "stakingCore in slot 0");
        assertEq(slots[1], bytes32(uint256(uint160(ROLE_REGISTRY))), "roleRegistry in slot 1");
        assertNotEq(slots[2], bytes32(0), "withdrawManager in slot 2");
    }

    /// @dev The ERC-7201 roots the new code uses must be empty on the live proxies before the
    /// upgrade.
    function _assertNamespacesEmpty(address proxy) internal view {
        // LanePause, LayerZero allowlist, credit redirect and rate limiter, BeHYPE oftAdapter,
        // adapter revoked pausers.
        bytes32[6] memory roots = [
            bytes32(0x577f33f768867bf7be7ab5578f7e38d2935e0b65c888fda3acd8a5012107ba00),
            0xa9f917c522fb3fd8673bbc655e92a5c1f1ee3df7bf7ad06a1821b937d0205e00,
            0xb868bd7fc06fef88c81262b11fe9b85cff6f00e2736baf361fa258c33ba8cd00,
            0xfc4b3847e0649a09792d4c694ef28e20c43dde62a8b3de98eff85ccb4e1f3000,
            0x6ae7a6bf42db151dbde7fd9ad20d515c04b1f81a9246a354ec610697aeff4b00,
            0x160cb7cd1c4cf71c5d942ebf5738f67351e613fff921ef12145f8b2fa4da5300
        ];
        for (uint256 i = 0; i < roots.length; ++i) {
            for (uint256 j = 0; j < 4; ++j) {
                assertEq(
                    vm.load(proxy, bytes32(uint256(roots[i]) + j)), bytes32(0), "namespace is empty"
                );
            }
        }
    }

    function _fingerprint(address app) internal view returns (bytes32) {
        OFTControlsApp oapp = OFTControlsApp(app);
        IERC20Metadata token = IERC20Metadata(oapp.token());
        bytes32 metadata = keccak256(
            abi.encode(token.name(), token.symbol(), token.decimals(), token.totalSupply())
        );
        bytes32 balances = keccak256(
            abi.encode(
                token.balanceOf(app),
                token.balanceOf(HYPE_OWNER_SAFE),
                token.balanceOf(OP_OWNER_SAFE),
                token.balanceOf(PAUSER_EOA),
                token.balanceOf(GUARDIAN_SAFE)
            )
        );
        bytes32 peers =
            keccak256(abi.encode(oapp.peers(HYPE_EID), oapp.peers(OP_EID), oapp.peers(SCROLL_EID)));
        bytes32 options = keccak256(
            abi.encode(
                oapp.enforcedOptions(HYPE_EID, 1),
                oapp.enforcedOptions(OP_EID, 1),
                oapp.enforcedOptions(SCROLL_EID, 1),
                oapp.enforcedOptions(OP_EID, 2)
            )
        );
        address delegate = IEndpointExtras(oapp.endpoint()).delegates(app);
        return keccak256(
            abi.encode(metadata, balances, peers, options, oapp.owner(), delegate, oapp.paused())
        );
    }
}

/// @dev The external surface both proxies share, for the fork helpers.
interface OFTControlsApp {
    function token() external view returns (address);
    function endpoint() external view returns (address);
    function owner() external view returns (address);
    function paused() external view returns (bool);
    function peers(uint32 eid) external view returns (bytes32);
    function enforcedOptions(uint32 eid, uint16 msgType) external view returns (bytes memory);
    function quoteSend(SendParam calldata params, bool payInLzToken)
        external
        view
        returns (MessagingFee memory);
    function send(SendParam calldata params, MessagingFee calldata fee, address refund)
        external
        payable
        returns (MessagingReceipt memory, OFTReceipt memory);
    function pauseBridge() external;
    function setPeer(uint32 eid, bytes32 peer) external;
}
