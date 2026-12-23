// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/Script.sol";
import {GnosisHelpers} from "script/utils/GnosisHelpers.sol";
import {OFTControlsBatchBuilder} from "script/oft-controls/OFTControlsBatchBuilder.sol";

interface ITimelockBatch {
    function scheduleBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) external;
    function executeBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt
    ) external payable;
}

/**
 * @notice Writes the Safe bundles that move the beHYPE OFTs to the controls implementation, then
 * runs them on the script's local fork as the real senders and checks that a second build is empty.
 *
 * HyperEVM (chain 999): one BeHYPETimelock batch upgrades the adapter and the native token, points
 * the token at the adapter, sets the RoleRegistry roles and configures the adapter's LayerZero
 * modules, including every lane limit and the aggregate inbound limit. The guardian Safe schedules
 * it and executes it after the delay.
 *
 *   ADAPTER_IMPL=0x... BEHYPE_IMPL=0x... forge script \
 *     script/oft-controls/UpgradeBatch.s.sol --rpc-url $HYPEREVM_RPC
 *
 * Optimism (chain 10): the OFT owner Safe sends the upgrade, the role grants and the module config
 * in one bundle.
 *
 *   OFT_IMPL=0x... forge script script/oft-controls/UpgradeBatch.s.sol --rpc-url $OPTIMISM_RPC
 *
 * Inputs come from config/oft-controls.json (OFT_CONTROLS_CONFIG overrides the path). Bundles go
 * to output/oft-controls/. Never run it with --broadcast: it only writes files and simulates.
 *
 * Revoking a pauser key after the upgrade (F11), outside this batch:
 * - HyperEVM adapter: a PROTOCOL_GUARDIAN holder (the guardian Safe, 3-of-6) calls
 *   `revokePauser(account)`, with no timelock delay. This covers the adapter only: the key keeps
 *   PROTOCOL_PAUSER in the RoleRegistry, and can still pause the rest of beHYPE, until the
 *   RoleRegistry owner (BeHYPETimelock, 30 min delay) revokes it there. BeHYPETimelock calls
 *   `restorePauser(account)` to undo it.
 * - OFT chains: the owner Safe calls `setRole(account, 1, false)` directly, with no delay (OP
 *   0x7646...ECFf and Scroll 0x3cD0...ECA3, both 4-of-7). The OFT has no revokePauser, because
 *   role 2 (UNPAUSER) is held only by the same Safe. If role 2 moves to a separate, faster key,
 *   let a role 2 holder call the existing setRole with (account, 1, false) only; that measured
 *   24,529 B, 47 B under EIP-170.
 */
contract UpgradeBatch is GnosisHelpers, OFTControlsBatchBuilder {
    string internal constant OUT = "output/oft-controls/";

    function run() external {
        string memory cfg =
            vm.readFile(vm.envOr("OFT_CONTROLS_CONFIG", string("config/oft-controls.json")));
        vm.createDir(OUT, true);
        if (block.chainid == 999) _runHyperEVM(cfg);
        else if (block.chainid == 10) _runOptimism(cfg);
        else revert("UpgradeBatch supports HyperEVM (999) and Optimism (10)");
    }

    function _runHyperEVM(string memory cfg) private {
        address adapterImpl = vm.envAddress("ADAPTER_IMPL");
        address tokenImpl = vm.envAddress("BEHYPE_IMPL");
        HyperEVMPlan memory plan = buildHyperEVM(cfg, adapterImpl, tokenImpl);
        string memory chainId = vm.parseJsonString(cfg, ".hyperEVM.chainId");
        if (plan.calls.length != 0) {
            (bytes memory schedule, bytes memory execute) = timelockPayloads(plan);
            Call[] memory one = new Call[](1);
            one[0] = Call(plan.timelock, schedule, "BeHYPETimelock.scheduleBatch");
            _write("hyperevm-timelock-schedule.json", chainId, plan.proposer, one);
            one[0] = Call(plan.timelock, execute, "BeHYPETimelock.executeBatch");
            _write("hyperevm-timelock-execute.json", chainId, plan.proposer, one);
        }
        console.log("timelock delay (s)", plan.delay);

        simulateHyperEVM(plan);
        HyperEVMPlan memory again = buildHyperEVM(cfg, adapterImpl, tokenImpl);
        require(again.calls.length == 0, "simulation left calls");
        console.log("simulation passed: a second build emits no calls");
    }

    function _runOptimism(string memory cfg) private {
        address oftImpl = vm.envAddress("OFT_IMPL");
        (Call[] memory calls, address owner) = buildOptimism(cfg, oftImpl);
        if (calls.length != 0) {
            _write(
                "optimism-owner.json", vm.parseJsonString(cfg, ".optimism.chainId"), owner, calls
            );
        }
        runAs(owner, calls);
        (Call[] memory again,) = buildOptimism(cfg, oftImpl);
        require(again.length == 0, "simulation left calls");
        console.log("simulation passed: a second build emits no calls");
    }

    /// @notice Schedules as the proposer, waits out the delay, then executes.
    function simulateHyperEVM(HyperEVMPlan memory plan) public {
        if (plan.calls.length == 0) return;
        (bytes memory schedule, bytes memory execute) = timelockPayloads(plan);
        Call[] memory one = new Call[](1);
        one[0] = Call(plan.timelock, schedule, "scheduleBatch");
        runAs(plan.proposer, one);
        vm.warp(vm.getBlockTimestamp() + plan.delay);
        one[0] = Call(plan.timelock, execute, "executeBatch");
        runAs(plan.proposer, one);
    }

    function runAs(address sender, Call[] memory calls) public {
        for (uint256 i = 0; i < calls.length; ++i) {
            vm.prank(sender);
            (bool ok, bytes memory ret) = calls[i].target.call(calls[i].data);
            if (!ok) {
                console.log("call reverted:", calls[i].note);
                assembly ("memory-safe") {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    function timelockPayloads(HyperEVMPlan memory plan)
        public
        pure
        returns (bytes memory schedule, bytes memory execute)
    {
        uint256 n = plan.calls.length;
        address[] memory targets = new address[](n);
        uint256[] memory values = new uint256[](n);
        bytes[] memory payloads = new bytes[](n);
        for (uint256 i = 0; i < n; ++i) {
            targets[i] = plan.calls[i].target;
            payloads[i] = plan.calls[i].data;
        }
        schedule = abi.encodeCall(
            ITimelockBatch.scheduleBatch,
            (targets, values, payloads, bytes32(0), plan.salt, plan.delay)
        );
        execute = abi.encodeCall(
            ITimelockBatch.executeBatch, (targets, values, payloads, bytes32(0), plan.salt)
        );
    }

    function _write(string memory file, string memory chainId, address safe, Call[] memory calls)
        private
    {
        string memory json = _getGnosisHeader(chainId, addressToHex(safe));
        for (uint256 i = 0; i < calls.length; ++i) {
            bool last = i + 1 == calls.length;
            json = string.concat(
                json,
                _getGnosisTransaction(
                    addressToHex(calls[i].target), iToHex(calls[i].data), "0", last
                )
            );
            console.log("  %s: %s", i + 1, calls[i].note);
        }
        vm.writeFile(string.concat(OUT, file), json);
        console.log("wrote %s%s (Safe %s)", OUT, file, safe);
    }
}
