// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";

interface ITimelockRoles {
    function getMinDelay() external view returns (uint256);
    function hasRole(bytes32 role, address account) external view returns (bool);
}

interface IOwnedApp {
    function owner() external view returns (address);
    function endpoint() external view returns (address);
    function token() external view returns (address);
}

/**
 * @notice Builds the calls that move the beHYPE OFTs to the controls implementation. Every call
 * comes from live state: a call is emitted only when the value on chain differs from the config, so
 * no call is a no-op that could revert at execution. An empty config value skips its call.
 * @dev Read-only. UpgradeBatch.s.sol writes the calls to Safe bundles, and the fork tests run them
 * through the real timelock and Safes.
 */
contract OFTControlsBatchBuilder is Script {
    struct Call {
        address target;
        bytes data;
        string note;
    }

    struct HyperEVMPlan {
        Call[] timelockCalls;
        Call[] ownerCalls;
        address timelock;
        address proposer;
        address owner;
        uint256 delay;
        bytes32 salt;
    }

    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant PROPOSER_ROLE = keccak256("PROPOSER_ROLE");
    bytes32 internal constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");

    Call[] private _calls;

    // ---------------------------------------------------------------------------------------------
    // HyperEVM: adapter and native token in one BeHYPETimelock batch, adapter config by its owner
    // ---------------------------------------------------------------------------------------------

    function buildHyperEVM(string memory cfg, address adapterImpl, address tokenImpl)
        public
        returns (HyperEVMPlan memory plan)
    {
        address adapter = vm.parseJsonAddress(cfg, ".hyperEVM.adapter");
        address token = vm.parseJsonAddress(cfg, ".hyperEVM.token");
        address registry = vm.parseJsonAddress(cfg, ".hyperEVM.roleRegistry");
        _checkImpl(adapter, adapterImpl, true);
        require(tokenImpl.code.length != 0, "no code at the BeHYPE implementation");
        (plan.timelock, plan.proposer, plan.delay) = _checkTimelock(cfg, adapter, registry);
        plan.salt = keccak256(bytes(vm.parseJsonString(cfg, ".hyperEVM.salt")));
        plan.owner = IOwnedApp(adapter).owner();

        delete _calls;
        _upgrade(adapter, adapterImpl, "BeHYPEOFTAdapter.upgradeToAndCall");
        _upgrade(token, tokenImpl, "BeHYPE.upgradeToAndCall");
        _setOFTAdapter(token, adapter);
        _registryGrants(cfg, registry);
        _registryRevokes(cfg, registry);
        plan.timelockCalls = _drain();

        _ownerConfig(cfg, ".hyperEVM", adapter);
        _aggregateInbound(cfg, adapter);
        plan.ownerCalls = _drain();
    }

    function _checkTimelock(string memory cfg, address adapter, address registry)
        private
        view
        returns (address timelock, address proposer, uint256 delay)
    {
        timelock = vm.parseJsonAddress(cfg, ".hyperEVM.timelock");
        proposer = vm.parseJsonAddress(cfg, ".hyperEVM.proposer");
        require(IOwnedApp(registry).owner() == timelock, "RoleRegistry owner is not the timelock");
        (bool ok, bytes memory ret) = adapter.staticcall(abi.encodeWithSignature("roleRegistry()"));
        require(ok && abi.decode(ret, (address)) == registry, "adapter roleRegistry differs");
        ITimelockRoles tl = ITimelockRoles(timelock);
        require(tl.hasRole(PROPOSER_ROLE, proposer), "proposer lacks PROPOSER_ROLE");
        bool openExecutor = tl.hasRole(EXECUTOR_ROLE, address(0));
        require(openExecutor || tl.hasRole(EXECUTOR_ROLE, proposer), "proposer cannot execute");
        delay = tl.getMinDelay();
    }

    function _setOFTAdapter(address token, address adapter) private {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSignature("oftAdapter()"));
        if (ok && ret.length == 32 && abi.decode(ret, (address)) == adapter) {
            console.log("KEEP BeHYPE.oftAdapter already", adapter);
            return;
        }
        _push(
            token,
            abi.encodeWithSignature("setOFTAdapter(address)", adapter),
            "BeHYPE.setOFTAdapter"
        );
    }

    function _registryGrants(string memory cfg, address registry) private {
        string[5] memory names = [
            "OFT_PAUSER_UNTIL",
            "OFT_BLACKLISTER",
            "OFT_WHITELISTER",
            "OFT_MESSAGE_OPERATOR",
            "OFT_EMERGENCY_GUARDIAN"
        ];
        for (uint256 i = 0; i < names.length; ++i) {
            _registryRole(cfg, registry, names[i], ".hyperEVM.grants.", true);
        }
    }

    function _registryRevokes(string memory cfg, address registry) private {
        _registryRole(cfg, registry, "PROTOCOL_PAUSER", ".hyperEVM.revokes.", false);
        _registryRole(cfg, registry, "PROTOCOL_ADMIN", ".hyperEVM.revokes.", false);
    }

    function _registryRole(
        string memory cfg,
        address registry,
        string memory name,
        string memory prefix,
        bool grant
    ) private {
        bytes32 role = keccak256(bytes(name));
        address[] memory holders = _addresses(cfg, string.concat(prefix, name));
        if (holders.length == 0) console.log("SKIP RoleRegistry %s: no holders in config", name);
        for (uint256 i = 0; i < holders.length; ++i) {
            bool held = ITimelockRoles(registry).hasRole(role, holders[i]);
            if (held == grant) {
                console.log("KEEP RoleRegistry %s %s", name, holders[i]);
                continue;
            }
            string memory fn = grant ? "grantRole(bytes32,address)" : "revokeRole(bytes32,address)";
            string memory note = string.concat(grant ? "grant " : "revoke ", name);
            _push(registry, abi.encodeWithSignature(fn, role, holders[i]), note);
        }
    }

    function _aggregateInbound(string memory cfg, address adapter) private {
        (bool hasLimit, uint256 limit) = _uint(cfg, ".hyperEVM.aggregateInbound.limit");
        (bool hasWindow, uint256 window) = _uint(cfg, ".hyperEVM.aggregateInbound.window");
        if (!hasLimit || !hasWindow) {
            console.log("SKIP setAggregateInboundCap: not set in config");
            return;
        }
        (bool ok, bytes memory ret) =
            adapter.staticcall(abi.encodeWithSignature("aggregateInboundCap()"));
        if (ok && ret.length == 128) {
            (,, uint256 liveLimit, uint256 liveWindow) =
                abi.decode(ret, (uint256, uint256, uint256, uint256));
            if (liveLimit == limit && liveWindow == window) return;
        }
        bytes memory data =
            abi.encodeWithSignature("setAggregateInboundCap(uint256,uint256)", limit, window);
        _push(adapter, data, "setAggregateInboundCap");
    }

    // ---------------------------------------------------------------------------------------------
    // Optimism: one owner Safe bundle with the upgrade, role grants and config
    // ---------------------------------------------------------------------------------------------

    function buildOptimism(string memory cfg, address oftImpl)
        public
        returns (Call[] memory ownerCalls, address owner)
    {
        address oft = vm.parseJsonAddress(cfg, ".optimism.oft");
        _checkImpl(oft, oftImpl, false);
        owner = IOwnedApp(oft).owner();

        delete _calls;
        _upgrade(oft, oftImpl, "BeHYPEOFT.upgradeToAndCall");
        _localRoles(cfg, oft);
        _ownerConfig(cfg, ".optimism", oft);
        ownerCalls = _drain();
    }

    /// @dev Solady role ids on BeHYPEOFT: PROTOCOL_PAUSER 1 to EMERGENCY_GUARDIAN 7.
    function _localRoles(string memory cfg, address oft) private {
        string[5] memory names = [
            "PAUSER_UNTIL", "BLACKLISTER", "WHITELISTER", "MESSAGE_OPERATOR", "EMERGENCY_GUARDIAN"
        ];
        for (uint256 i = 0; i < names.length; ++i) {
            _localRole(cfg, oft, names[i], i + 3, ".optimism.grants.", true);
        }
        _localRole(cfg, oft, "PROTOCOL_PAUSER", 1, ".optimism.revokes.", false);
    }

    function _localRole(
        string memory cfg,
        address oft,
        string memory name,
        uint256 id,
        string memory prefix,
        bool grant
    ) private {
        address[] memory holders = _addresses(cfg, string.concat(prefix, name));
        if (holders.length == 0) console.log("SKIP OFT role %s: no holders in config", name);
        for (uint256 i = 0; i < holders.length; ++i) {
            bytes memory query =
                abi.encodeWithSignature("hasRole(address,uint256)", holders[i], id);
            (bool ok, bytes memory ret) = oft.staticcall(query);
            if (ok && abi.decode(ret, (bool)) == grant) {
                console.log("KEEP OFT role %s %s", name, holders[i]);
                continue;
            }
            bytes memory data =
                abi.encodeWithSignature("setRole(address,uint256,bool)", holders[i], id, grant);
            _push(oft, data, string.concat(grant ? "grant " : "revoke ", name));
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Owner config shared by both chains
    // ---------------------------------------------------------------------------------------------

    function _ownerConfig(string memory cfg, string memory chain, address app) private {
        _pauseDuration(cfg, chain, app);
        for (uint256 i = 0; vm.keyExistsJson(cfg, _lane(chain, i, "")); ++i) {
            uint32 eid = uint32(vm.parseJsonUint(cfg, _lane(chain, i, ".eid")));
            _rateLimit(cfg, _lane(chain, i, ".outbound"), app, eid, false);
            _rateLimit(cfg, _lane(chain, i, ".inbound"), app, eid, true);
        }
        _escrow(cfg, chain, app);
        _allowlistMode(cfg, chain, app);
    }

    function _pauseDuration(string memory cfg, string memory chain, address app) private {
        (bool set, uint256 duration) = _uint(cfg, string.concat(chain, ".pauseUntilDuration"));
        if (!set) {
            console.log("SKIP setPauseUntilDuration: not set in config");
            return;
        }
        (bool ok, uint256 live) = _readUint(app, abi.encodeWithSignature("pauseUntilDuration()"));
        if (ok && live == duration) return;
        _push(
            app,
            abi.encodeWithSignature("setPauseUntilDuration(uint256)", duration),
            "setPauseUntilDuration"
        );
    }

    function _rateLimit(string memory cfg, string memory key, address app, uint32 eid, bool inbound)
        private
    {
        (bool hasLimit, uint256 limit) = _uint(cfg, string.concat(key, ".limit"));
        (bool hasWindow, uint256 window) = _uint(cfg, string.concat(key, ".window"));
        (bool hasFloor, uint256 floor) = _uint(cfg, string.concat(key, ".floor"));
        string memory lane = string.concat(vm.toString(eid), inbound ? " in" : " out");
        if (!hasLimit || !hasWindow) console.log("SKIP setRateLimit %s: not set in config", lane);
        if (hasLimit && hasWindow) {
            require(!hasFloor || floor <= limit, "config floor is above the lane limit");
            (bool ok, bytes memory ret) =
                app.staticcall(abi.encodeWithSignature("rateLimits(uint32,bool)", eid, inbound));
            bool same;
            if (ok && ret.length == 128) {
                (,, uint256 liveLimit, uint256 liveWindow) =
                    abi.decode(ret, (uint256, uint256, uint256, uint256));
                same = liveLimit == limit && liveWindow == window;
            }
            if (!same) {
                bytes memory data = abi.encodeWithSignature(
                    "setRateLimit(uint32,bool,uint256,uint256)", eid, inbound, limit, window
                );
                _push(app, data, string.concat("setRateLimit ", lane));
            }
        }
        if (!hasFloor) return;
        (bool okFloor, uint256 liveFloor) =
            _readUint(app, abi.encodeWithSignature("rateLimitFloor(uint32,bool)", eid, inbound));
        if (okFloor && liveFloor == floor) return;
        bytes memory floorData =
            abi.encodeWithSignature("setRateLimitFloor(uint32,bool,uint256)", eid, inbound, floor);
        _push(app, floorData, string.concat("setRateLimitFloor ", lane));
    }

    function _escrow(string memory cfg, string memory chain, address app) private {
        string memory value = vm.parseJsonString(cfg, string.concat(chain, ".escrow"));
        if (bytes(value).length == 0) {
            console.log("SKIP setEscrow: not set in config");
            return;
        }
        address escrow = vm.parseAddress(value);
        (bool ok, uint256 live) = _readUint(app, abi.encodeWithSignature("escrow()"));
        if (ok && address(uint160(live)) == escrow) return;
        _push(app, abi.encodeWithSignature("setEscrow(address)", escrow), "setEscrow");
    }

    function _allowlistMode(string memory cfg, string memory chain, address app) private {
        string memory value = vm.parseJsonString(cfg, string.concat(chain, ".allowlistMode"));
        if (bytes(value).length == 0) {
            console.log("SKIP setAllowlistMode: not set in config");
            return;
        }
        uint256 mode = _modeId(value);
        (bool ok, uint256 live) = _readUint(app, abi.encodeWithSignature("allowlistMode()"));
        if (ok && live == mode) return;
        _push(
            app, abi.encodeWithSignature("setAllowlistMode(uint8)", uint8(mode)), "setAllowlistMode"
        );
    }

    function _modeId(string memory value) private pure returns (uint256) {
        bytes32 h = keccak256(bytes(value));
        if (h == keccak256("Blacklist")) return 1;
        if (h == keccak256("Whitelist")) return 2;
        revert("allowlistMode must be empty, Blacklist or Whitelist");
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    /// @dev Reads the implementation's immutables back, so a wrong endpoint or token cannot slip
    /// in.
    function _checkImpl(address proxy, address impl, bool adapter) private view {
        require(impl.code.length != 0, "no code at the implementation: run DeployImpl first");
        require(
            IOwnedApp(impl).endpoint() == IOwnedApp(proxy).endpoint(),
            "implementation endpoint differs"
        );
        if (adapter) {
            require(
                IOwnedApp(impl).token() == IOwnedApp(proxy).token(), "implementation token differs"
            );
        }
    }

    function _upgrade(address proxy, address impl, string memory note) private {
        if (address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT)))) == impl) {
            console.log("KEEP %s: already on", note, impl);
            return;
        }
        _push(
            proxy, abi.encodeWithSignature("upgradeToAndCall(address,bytes)", impl, bytes("")), note
        );
    }

    function _push(address target, bytes memory data, string memory note) private {
        console.log("CALL %s", note);
        _calls.push(Call(target, data, note));
    }

    function _drain() private returns (Call[] memory out) {
        out = new Call[](_calls.length);
        for (uint256 i = 0; i < out.length; ++i) {
            out[i] = _calls[i];
        }
        delete _calls;
    }

    function _uint(string memory cfg, string memory key) private pure returns (bool, uint256) {
        string memory value = vm.parseJsonString(cfg, key);
        if (bytes(value).length == 0) return (false, 0);
        return (true, vm.parseUint(value));
    }

    function _addresses(string memory cfg, string memory key)
        private
        pure
        returns (address[] memory)
    {
        return abi.decode(vm.parseJson(cfg, key), (address[]));
    }

    function _readUint(address app, bytes memory data) private view returns (bool, uint256) {
        (bool ok, bytes memory ret) = app.staticcall(data);
        if (!ok || ret.length != 32) return (false, 0);
        return (true, abi.decode(ret, (uint256)));
    }

    function _lane(string memory chain, uint256 i, string memory field)
        private
        pure
        returns (string memory)
    {
        return string.concat(chain, ".lanes[", vm.toString(i), "]", field);
    }
}
