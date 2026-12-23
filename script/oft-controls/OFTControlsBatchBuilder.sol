// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {
    RateLimiterUtils
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/rate-limiter/libs/RateLimiterUtils.sol";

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
 * comes from live state: a call is emitted only when the value on chain differs from the config.
 * Roles, escrow and mode are optional; an empty value skips the call.
 * @dev LayerZero closes a rate limit id with no active config in both directions. The builder
 * therefore requires a config for every lane in the file (or `closed: true`) and, on HyperEVM, for
 * the aggregate inbound id, and puts them in the same batch as the upgrade. Read-only:
 * UpgradeBatch.s.sol writes the calls to Safe bundles and the fork tests run them.
 */
contract OFTControlsBatchBuilder is Script {
    struct Call {
        address target;
        bytes data;
        string note;
    }

    struct HyperEVMPlan {
        Call[] calls;
        address timelock;
        address proposer;
        uint256 delay;
        bytes32 salt;
    }

    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant PROPOSER_ROLE = keccak256("PROPOSER_ROLE");
    bytes32 internal constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");
    uint256 internal constant AGGREGATE_INBOUND_ID = uint256(type(uint32).max) + 1;

    Call[] private _calls;
    IRateLimiter.SetRateLimitConfigParam[] private _limits;

    // ---------------------------------------------------------------------------------------------
    // HyperEVM: one BeHYPETimelock batch with both upgrades, roles and the adapter config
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

        delete _calls;
        _upgrade(adapter, adapterImpl, "BeHYPEOFTAdapter.upgradeToAndCall");
        _upgrade(token, tokenImpl, "BeHYPE.upgradeToAndCall");
        _setOFTAdapter(token, adapter);
        string[3] memory grants = ["OFT_BLACKLISTER", "OFT_WHITELISTER", "OFT_MESSAGE_OPERATOR"];
        for (uint256 i = 0; i < grants.length; ++i) {
            _registryRole(cfg, registry, grants[i], ".hyperEVM.grants.", true);
        }
        _registryRole(cfg, registry, "PROTOCOL_PAUSER", ".hyperEVM.revokes.", false);
        _registryRole(cfg, registry, "PROTOCOL_ADMIN", ".hyperEVM.revokes.", false);

        delete _limits;
        _laneLimits(cfg, ".hyperEVM", adapter);
        _aggregateLimit(cfg, adapter);
        _pushLimits(adapter);
        _creditRedirect(cfg, ".hyperEVM", adapter);
        _allowlistMode(cfg, ".hyperEVM", adapter);
        plan.calls = _drain();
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
            if (ITimelockRoles(registry).hasRole(role, holders[i]) == grant) {
                console.log("KEEP RoleRegistry %s %s", name, holders[i]);
                continue;
            }
            string memory fn = grant ? "grantRole(bytes32,address)" : "revokeRole(bytes32,address)";
            string memory note = string.concat(grant ? "grant " : "revoke ", name);
            _push(registry, abi.encodeWithSignature(fn, role, holders[i]), note);
        }
    }

    /// @dev The aggregate id limits inbound only. Its config is required: an inactive config closes
    /// every inbound lane.
    function _aggregateLimit(string memory cfg, address adapter) private {
        (bool hasLimit, uint256 limit) = _uint(cfg, ".hyperEVM.aggregateInbound.limit");
        (bool hasWindow, uint256 window) = _uint(cfg, ".hyperEVM.aggregateInbound.window");
        require(
            hasLimit && hasWindow, "set hyperEVM.aggregateInbound: unset it closes all receives"
        );
        IRateLimiter.RateLimitConfig memory config = IRateLimiter.RateLimitConfig(
            true, false, true, false, false, 0, _u96(limit), 0, _u32(window)
        );
        _queueLimit(adapter, AGGREGATE_INBOUND_ID, config, "aggregate inbound");
    }

    // ---------------------------------------------------------------------------------------------
    // Optimism: one owner Safe bundle with the upgrade, roles and config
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
        string[3] memory grants = ["BLACKLISTER", "WHITELISTER", "MESSAGE_OPERATOR"];
        for (uint256 i = 0; i < grants.length; ++i) {
            _localRole(cfg, oft, grants[i], i + 3, ".optimism.grants.", true);
        }
        _localRole(cfg, oft, "PROTOCOL_PAUSER", 1, ".optimism.revokes.", false);

        delete _limits;
        _laneLimits(cfg, ".optimism", oft);
        _pushLimits(oft);
        _creditRedirect(cfg, ".optimism", oft);
        _allowlistMode(cfg, ".optimism", oft);
        ownerCalls = _drain();
    }

    /// @dev Solady role ids on BeHYPEOFT: PROTOCOL_PAUSER 1 to MESSAGE_OPERATOR 5.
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
    // Module config shared by both chains
    // ---------------------------------------------------------------------------------------------

    /// @dev Every lane in the file needs limits in both directions or `closed: true`, so the
    /// upgrade never leaves a lane without a decision.
    function _laneLimits(string memory cfg, string memory chain, address app) private {
        for (uint256 i = 0; vm.keyExistsJson(cfg, _lane(chain, i, "")); ++i) {
            uint256 eid = vm.parseJsonUint(cfg, _lane(chain, i, ".eid"));
            string memory name = vm.parseJsonString(cfg, _lane(chain, i, ".name"));
            if (vm.parseJsonBool(cfg, _lane(chain, i, ".closed"))) {
                IRateLimiter.RateLimitConfig memory closed;
                _queueLimit(app, eid, closed, string.concat(name, " (closed)"));
                continue;
            }
            (bool hasOut, uint256 outLimit) = _uint(cfg, _lane(chain, i, ".outbound.limit"));
            (bool hasOutWindow, uint256 outWindow) =
                _uint(cfg, _lane(chain, i, ".outbound.window"));
            (bool hasIn, uint256 inLimit) = _uint(cfg, _lane(chain, i, ".inbound.limit"));
            (bool hasInWindow, uint256 inWindow) = _uint(cfg, _lane(chain, i, ".inbound.window"));
            require(
                hasOut && hasOutWindow && hasIn && hasInWindow,
                string.concat("set limits for lane ", name, " or mark it closed")
            );
            IRateLimiter.RateLimitConfig memory config = IRateLimiter.RateLimitConfig(
                true,
                true,
                true,
                false,
                false,
                _u96(outLimit),
                _u96(inLimit),
                _u32(outWindow),
                _u32(inWindow)
            );
            _queueLimit(app, eid, config, name);
        }
    }

    function _queueLimit(
        address app,
        uint256 id,
        IRateLimiter.RateLimitConfig memory config,
        string memory name
    ) private {
        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("rateLimits(uint256)", id));
        // Before the upgrade the getter is missing and the namespace is empty (check-storage.sh).
        bool same = ok && ret.length == 256
            ? _sameLimit(abi.decode(ret, (IRateLimiter.RateLimit)), config)
            : !config.active;
        if (same) {
            console.log("KEEP rate limit %s", name);
            return;
        }
        console.log("SET  rate limit %s", name);
        _limits.push(IRateLimiter.SetRateLimitConfigParam(id, config));
    }

    function _sameLimit(
        IRateLimiter.RateLimit memory live,
        IRateLimiter.RateLimitConfig memory want
    ) private pure returns (bool) {
        uint24 bitmap = RateLimiterUtils.encodeConfigBitmap(
            want.active,
            want.outboundEnabled,
            want.inboundEnabled,
            want.netAccountingEnabled,
            want.addressExemptionEnabled
        );
        return live.configBitmap == bitmap && live.outboundLimit == want.outboundLimit
            && live.inboundLimit == want.inboundLimit && live.outboundWindow == want.outboundWindow
            && live.inboundWindow == want.inboundWindow;
    }

    function _pushLimits(address app) private {
        uint256 n = _limits.length;
        if (n == 0) return;
        IRateLimiter.SetRateLimitConfigParam[] memory params =
            new IRateLimiter.SetRateLimitConfigParam[](n);
        for (uint256 i = 0; i < n; ++i) {
            params[i] = _limits[i];
        }
        bytes memory data = abi.encodeCall(IRateLimiter.setRateLimitConfigs, (params));
        _push(app, data, string.concat("setRateLimitConfigs (", vm.toString(n), " ids)"));
        delete _limits;
    }

    /// @dev The credit redirect reads this contract's own allowlist.
    function _creditRedirect(string memory cfg, string memory chain, address app) private {
        string memory value = vm.parseJsonString(cfg, string.concat(chain, ".escrow"));
        if (bytes(value).length == 0) {
            console.log("SKIP setCreditRedirectConfig: no escrow in config");
            return;
        }
        address escrow = vm.parseAddress(value);
        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("creditRedirectConfig()"));
        if (ok && ret.length == 64) {
            (address liveAllowlist, address liveEscrow) = abi.decode(ret, (address, address));
            if (liveAllowlist == app && liveEscrow == escrow) return;
        }
        bytes memory data =
            abi.encodeWithSignature("setCreditRedirectConfig((address,address))", app, escrow);
        _push(app, data, "setCreditRedirectConfig");
    }

    function _allowlistMode(string memory cfg, string memory chain, address app) private {
        string memory value = vm.parseJsonString(cfg, string.concat(chain, ".allowlistMode"));
        if (bytes(value).length == 0) {
            console.log("SKIP setAllowlistMode: not set in config");
            return;
        }
        string memory escrow = vm.parseJsonString(cfg, string.concat(chain, ".escrow"));
        require(bytes(escrow).length != 0, "a non-Open allowlist mode needs an escrow");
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
        require(IOwnedApp(impl).endpoint() == IOwnedApp(proxy).endpoint(), "endpoint differs");
        if (adapter) require(IOwnedApp(impl).token() == IOwnedApp(proxy).token(), "token differs");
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

    function _u96(uint256 value) private pure returns (uint96) {
        require(value <= type(uint96).max, "limit does not fit uint96");
        return uint96(value);
    }

    function _u32(uint256 value) private pure returns (uint32) {
        require(value != 0 && value <= type(uint32).max, "window must be 1 to 2^32-1 seconds");
        return uint32(value);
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
