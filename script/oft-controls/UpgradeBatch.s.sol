// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/Script.sol";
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
 * @notice Runs the upgrade calls on the script's local fork as the real senders, checks that a
 * second build is empty, then writes the Safe bundles. script/oft-controls/README.md has the steps.
 *
 * HyperEVM (chain 999): one BeHYPETimelock batch upgrades the adapter and the native token, points
 * the token at the adapter, sets the RoleRegistry roles and configures the adapter's LayerZero
 * modules, including every lane limit and the aggregate inbound limit. The guardian Safe schedules
 * it and executes it after the delay. If a lane is closed, the adapter owner Safe gets its own
 * bundle, because only the owner can change a peer.
 *
 *   ADAPTER_IMPL=0x... BEHYPE_IMPL=0x... SCROLL_RPC=... forge script \
 *     script/oft-controls/UpgradeBatch.s.sol --rpc-url $HYPEREVM_RPC
 *
 * Optimism (chain 10): the OFT owner Safe sends everything in one bundle.
 *
 *   OFT_IMPL=0x... SCROLL_RPC=... forge script script/oft-controls/UpgradeBatch.s.sol \
 *     --rpc-url $OPTIMISM_RPC
 *
 * Inputs come from config/oft-controls.json (OFT_CONTROLS_CONFIG overrides the path). Bundles go
 * to output/oft-controls/. Never run it with --broadcast: it only simulates and writes files.
 */
contract UpgradeBatch is OFTControlsBatchBuilder {
    function run() external {
        string memory cfg =
            vm.readFile(vm.envOr("OFT_CONTROLS_CONFIG", string("config/oft-controls.json")));
        if (block.chainid == 999) {
            runHyperEVM(cfg, vm.envAddress("ADAPTER_IMPL"), vm.envAddress("BEHYPE_IMPL"));
        } else if (block.chainid == 10) {
            runOptimism(cfg, vm.envAddress("OFT_IMPL"));
        } else {
            revert("UpgradeBatch supports HyperEVM (999) and Optimism (10)");
        }
    }

    function runHyperEVM(string memory cfg, address adapterImpl, address tokenImpl) public {
        vm.createDir(_out(), true);
        _removeOutput("hyperevm-timelock-schedule.json");
        _removeOutput("hyperevm-timelock-execute.json");
        _removeOutput("hyperevm-adapter-owner.json");

        HyperEVMPlan memory plan = buildHyperEVM(cfg, adapterImpl, tokenImpl);
        simulateHyperEVM(plan);
        HyperEVMPlan memory again = buildHyperEVM(cfg, adapterImpl, tokenImpl);
        require(again.calls.length == 0 && again.ownerCalls.length == 0, "simulation left calls");
        console.log("simulation passed: a second build emits no calls");

        console.log("timelock delay (s)", plan.delay);
        _writeBundle("hyperevm-adapter-owner.json", plan.owner, plan.ownerCalls);
        if (plan.calls.length == 0) return;
        for (uint256 i = 0; i < plan.calls.length; ++i) {
            console.log("  timelock call %s: %s", i + 1, plan.calls[i].note);
        }
        (Call[] memory schedule, Call[] memory execute) = _timelockCalls(plan);
        _writeBundle("hyperevm-timelock-schedule.json", plan.proposer, schedule);
        _writeBundle("hyperevm-timelock-execute.json", plan.proposer, execute);
    }

    function runOptimism(string memory cfg, address oftImpl) public {
        vm.createDir(_out(), true);
        _removeOutput("optimism-owner.json");

        (Call[] memory calls, address owner) = buildOptimism(cfg, oftImpl);
        runAs(owner, calls);
        (Call[] memory again,) = buildOptimism(cfg, oftImpl);
        require(again.length == 0, "simulation left calls");
        console.log("simulation passed: a second build emits no calls");
        _writeBundle("optimism-owner.json", owner, calls);
    }

    /// @notice Schedules as the proposer, waits out the delay, executes, then runs the owner calls.
    function simulateHyperEVM(HyperEVMPlan memory plan) public {
        if (plan.calls.length != 0) {
            (Call[] memory schedule, Call[] memory execute) = _timelockCalls(plan);
            runAs(plan.proposer, schedule);
            vm.warp(vm.getBlockTimestamp() + plan.delay);
            runAs(plan.proposer, execute);
        }
        runAs(plan.owner, plan.ownerCalls);
    }

    function _timelockCalls(HyperEVMPlan memory plan)
        private
        pure
        returns (Call[] memory schedule, Call[] memory execute)
    {
        (bytes memory scheduleData, bytes memory executeData) = timelockPayloads(plan);
        schedule = new Call[](1);
        schedule[0] = Call(plan.timelock, scheduleData, "BeHYPETimelock.scheduleBatch");
        execute = new Call[](1);
        execute[0] = Call(plan.timelock, executeData, "BeHYPETimelock.executeBatch");
    }

    function _out() internal view virtual override returns (string memory) {
        return "output/oft-controls/";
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
}
