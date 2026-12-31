// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/Script.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {
    RateLimiterUtils
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/rate-limiter/libs/RateLimiterUtils.sol";
import {
    EnforcedOptionParam
} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppOptionsType3.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {SafeBundles} from "script/oft-controls/SafeBundles.sol";
import {BeHYPE} from "src/BeHYPE.sol";
import {BeHYPEOFT} from "src/BeHYPEOFT.sol";
import {BeHYPEOFTAdapter} from "src/BeHYPEOFTAdapter.sol";

interface ITimelockRoles {
    function getMinDelay() external view returns (uint256);
    function hasRole(bytes32 role, address account) external view returns (bool);
}

/// @dev The RoleRegistry and BeHYPEOFT both use Solady EnumerableRoles, where the owner sets roles.
interface IEnumerableRoles {
    function hasRole(address holder, uint256 role) external view returns (bool);
    function roleHolders(uint256 role) external view returns (address[] memory);
    function setRole(address holder, uint256 role, bool active) external payable;
}

interface IOwnedApp {
    function owner() external view returns (address);
    function endpoint() external view returns (address);
    function token() external view returns (address);
    function peers(uint32 eid) external view returns (bytes32);
    function setPeer(uint32 eid, bytes32 peer) external;
    function enforcedOptions(uint32 eid, uint16 msgType) external view returns (bytes memory);
    function setEnforcedOptions(EnforcedOptionParam[] calldata options) external;
}

/**
 * @notice Builds the calls that move the beHYPE OFTs to the controls implementation. Every call
 * comes from live state: a call is emitted only when the value on chain differs from the config.
 * script/oft-controls/README.md lists the config fields and every check that stops a build.
 * @dev LayerZero closes a rate limit id with no active config in both directions. The builder
 * therefore requires a config entry for every live peer and, on HyperEVM, for the aggregate inbound
 * id, and puts them in the same batch as the upgrade. It writes nothing: UpgradeBatch.s.sol writes
 * the calls to Safe bundles and the fork tests run them.
 */
abstract contract OFTControlsBatchBuilder is SafeBundles {
    using OptionsBuilder for bytes;

    struct HyperEVMPlan {
        Call[] calls;
        address timelock;
        address proposer;
        uint256 delay;
        bytes32 salt;
        /// Calls only the adapter owner Safe can make: zero peers and enforced options.
        Call[] ownerCalls;
        address owner;
    }

    struct Lane {
        uint32 eid;
        string name;
        bool closed;
        IRateLimiter.RateLimitConfig config;
        /// Enforced lzReceive gas at the destination for messages with a compose; 0 keeps it.
        uint128 composeGas;
    }

    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant PROPOSER_ROLE = keccak256("PROPOSER_ROLE");
    bytes32 internal constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");
    uint256 internal constant AGGREGATE_INBOUND_ID = uint256(type(uint32).max) + 1;
    /// LayerZero V2 numbers its mainnet endpoints from 30100, below 31000.
    uint32 internal constant FIRST_EID = 30_100;
    uint32 internal constant LAST_EID = 30_999;
    uint256 internal constant MAX_WINDOW = 30 days;
    uint256 internal constant MIN_LIMIT = 1 ether;
    /// The OFT message type for a transfer with a compose message.
    uint16 internal constant SEND_AND_CALL = 2;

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
        address endpoint = IOwnedApp(adapter).endpoint();
        require(IOwnedApp(adapter).token() == token, "config token is not the adapter's token");
        _requireLocalBuild(
            adapterImpl,
            abi.encodePacked(type(BeHYPEOFTAdapter).creationCode, abi.encode(token, endpoint))
        );
        _requireLocalBuild(tokenImpl, type(BeHYPE).creationCode);
        (plan.timelock, plan.proposer, plan.delay) = _checkTimelock(cfg, adapter, registry);
        plan.salt = keccak256(bytes(vm.parseJsonString(cfg, ".hyperEVM.salt")));
        Lane[] memory lanes = _checkLanes(cfg, ".hyperEVM", adapter);

        delete _calls;
        _upgrade(adapter, adapterImpl, "BeHYPEOFTAdapter.upgradeToAndCall");
        _upgrade(token, tokenImpl, "BeHYPE.upgradeToAndCall");
        _setOFTAdapter(token, adapter);
        _hyperEVMRoles(cfg, registry, adapter);

        delete _limits;
        _laneLimits(adapter, lanes);
        _queueLimit(adapter, AGGREGATE_INBOUND_ID, _aggregateLimit(cfg), "aggregate inbound");
        _pushLimits(adapter);
        _escrowAndMode(cfg, ".hyperEVM", adapter, token);
        plan.calls = _drain();

        plan.owner = IOwnedApp(adapter).owner();
        _closePeers(adapter, lanes);
        _composeGas(adapter, lanes);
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

    function _hyperEVMRoles(string memory cfg, address registry, address adapter) private {
        string memory chain = ".hyperEVM";
        _role(cfg, chain, registry, "PROTOCOL_PAUSER", uint256(keccak256("PROTOCOL_PAUSER")));
        _role(cfg, chain, registry, "PROTOCOL_ADMIN", uint256(keccak256("PROTOCOL_ADMIN")));
        string[3] memory listed = ["OFT_BLACKLISTER", "OFT_WHITELISTER", "OFT_MESSAGE_OPERATOR"];
        for (uint256 i = 0; i < listed.length; ++i) {
            uint256 id = uint256(keccak256(bytes(listed[i])));
            _checkListedHolders(cfg, chain, registry, listed[i], id);
            _role(cfg, chain, registry, listed[i], id);
        }
        _checkOperators(cfg, chain, listed[2]);
        _checkPauserRemains(
            cfg, chain, registry, uint256(keccak256("PROTOCOL_PAUSER")), adapter
        );
    }

    /// @dev The aggregate id limits inbound only. Its config is required: an inactive config closes
    /// every inbound lane.
    function _aggregateLimit(string memory cfg)
        private
        pure
        returns (IRateLimiter.RateLimitConfig memory config)
    {
        config.active = true;
        config.inboundEnabled = true;
        string memory key = ".hyperEVM.aggregateInbound";
        (config.inboundLimit, config.inboundWindow) = _limit(cfg, key, "aggregate inbound");
    }

    // ---------------------------------------------------------------------------------------------
    // Optimism: one owner Safe bundle with the upgrade, roles and config
    // ---------------------------------------------------------------------------------------------

    function buildOptimism(string memory cfg, address oftImpl)
        public
        returns (Call[] memory ownerCalls, address owner)
    {
        string memory chain = ".optimism";
        address oft = vm.parseJsonAddress(cfg, ".optimism.oft");
        _requireLocalBuild(
            oftImpl,
            abi.encodePacked(
                type(BeHYPEOFT).creationCode, abi.encode(IOwnedApp(oft).endpoint())
            )
        );
        owner = IOwnedApp(oft).owner();
        Lane[] memory lanes = _checkLanes(cfg, chain, oft);

        delete _calls;
        _upgrade(oft, oftImpl, "BeHYPEOFT.upgradeToAndCall");
        // Solady role ids on BeHYPEOFT: PROTOCOL_PAUSER 1 to MESSAGE_OPERATOR 5.
        _role(cfg, chain, oft, "PROTOCOL_PAUSER", 1);
        string[3] memory listed = ["BLACKLISTER", "WHITELISTER", "MESSAGE_OPERATOR"];
        for (uint256 i = 0; i < listed.length; ++i) {
            _checkListedHolders(cfg, chain, oft, listed[i], i + 3);
            _role(cfg, chain, oft, listed[i], i + 3);
        }
        _checkOperators(cfg, chain, listed[2]);
        _checkPauserRemains(cfg, chain, oft, 1, oft);

        delete _limits;
        _laneLimits(oft, lanes);
        _pushLimits(oft);
        _escrowAndMode(cfg, chain, oft, oft);
        _closePeers(oft, lanes);
        _composeGas(oft, lanes);
        ownerCalls = _drain();
    }

    // ---------------------------------------------------------------------------------------------
    // Roles
    // ---------------------------------------------------------------------------------------------

    /// @dev Emits a call for each configured grant or revoke the chain does not have yet.
    function _role(
        string memory cfg,
        string memory chain,
        address target,
        string memory name,
        uint256 id
    ) private {
        for (uint256 k = 0; k < 2; ++k) {
            bool grant = k == 0;
            address[] memory holders = _holders(cfg, chain, grant, name);
            for (uint256 i = 0; i < holders.length; ++i) {
                if (IEnumerableRoles(target).hasRole(holders[i], id) == grant) {
                    console.log("KEEP role %s %s", name, holders[i]);
                    continue;
                }
                _push(
                    target,
                    abi.encodeCall(IEnumerableRoles.setRole, (holders[i], id, grant)),
                    string.concat(grant ? "grant " : "revoke ", name)
                );
            }
        }
    }

    /// @dev These roles have no effect before the upgrade, so a holder that is already on chain and
    /// not in the config would gain power the config does not show.
    function _checkListedHolders(
        string memory cfg,
        string memory chain,
        address target,
        string memory name,
        uint256 id
    ) private view {
        address[] memory live = IEnumerableRoles(target).roleHolders(id);
        address[] memory grants = _holders(cfg, chain, true, name);
        address[] memory revokes = _holders(cfg, chain, false, name);
        for (uint256 i = 0; i < live.length; ++i) {
            require(
                _contains(grants, live[i]) || _contains(revokes, live[i]),
                string.concat(
                    "a holder of ", name, " is not in the config: ", vm.toString(live[i])
                )
            );
        }
    }

    /// @dev clear and burn are permanent, so one key must not be able to make them alone.
    function _checkOperators(string memory cfg, string memory chain, string memory name)
        private
        view
    {
        address[] memory holders = _holders(cfg, chain, true, name);
        for (uint256 i = 0; i < holders.length; ++i) {
            require(holders[i].code.length != 0, "a MESSAGE_OPERATOR holder must be a contract");
        }
    }

    /// @dev Counts the holders that can pause `app` once the batch has run.
    function _checkPauserRemains(
        string memory cfg,
        string memory chain,
        address target,
        uint256 id,
        address app
    ) private view {
        address[] memory live = IEnumerableRoles(target).roleHolders(id);
        address[] memory grants = _holders(cfg, chain, true, "PROTOCOL_PAUSER");
        address[] memory revokes = _holders(cfg, chain, false, "PROTOCOL_PAUSER");
        require(
            _remains(live, revokes, app) || _remains(grants, revokes, app),
            string.concat("the batch would leave no pauser on ", chain)
        );
    }

    function _remains(address[] memory holders, address[] memory revokes, address app)
        private
        view
        returns (bool)
    {
        for (uint256 i = 0; i < holders.length; ++i) {
            if (!_contains(revokes, holders[i]) && !_isRevokedOn(app, holders[i])) return true;
        }
        return false;
    }

    /// @dev Only the adapter has isPauserRevoked, and only once it is upgraded.
    function _isRevokedOn(address app, address account) internal view returns (bool) {
        (bool ok, uint256 revoked) =
            _readUint(app, abi.encodeCall(BeHYPEOFTAdapter.isPauserRevoked, (account)));
        return ok && revoked != 0;
    }

    function _holders(
        string memory cfg,
        string memory chain,
        bool grant,
        string memory name
    ) private view returns (address[] memory) {
        string memory key = string.concat(chain, grant ? ".grants." : ".revokes.", name);
        if (!vm.keyExistsJson(cfg, key)) return new address[](0);
        return vm.parseJsonAddressArray(cfg, key);
    }

    function _contains(address[] memory list, address account) private pure returns (bool) {
        for (uint256 i = 0; i < list.length; ++i) {
            if (list[i] == account) return true;
        }
        return false;
    }

    // ---------------------------------------------------------------------------------------------
    // Lane checks
    // ---------------------------------------------------------------------------------------------

    /// @dev Reads the chain's lanes and stops the build when a limit cannot work with the other side
    /// of its lane or when the config and the live peers disagree.
    function _checkLanes(string memory cfg, string memory chain, address app)
        private
        returns (Lane[] memory lanes)
    {
        _checkRoutes(cfg, ".hyperEVM", ".optimism");
        _checkRoutes(cfg, ".optimism", ".hyperEVM");
        lanes = _readLanes(cfg, ".hyperEVM");
        uint256 aggregate = _aggregateLimit(cfg).inboundLimit;
        for (uint256 i = 0; i < lanes.length; ++i) {
            require(
                aggregate >= lanes[i].config.inboundLimit,
                string.concat("aggregate inbound limit is below lane ", lanes[i].name)
            );
        }
        lanes = _readLanes(cfg, chain);
        _checkLivePeers(app, lanes);
    }

    /// @dev A transfer that leaves `from` must fit the limit that receives it on `to`: capacity
    /// never exceeds the limit, so waiting does not deliver a larger one.
    function _checkRoutes(string memory cfg, string memory from, string memory to) private {
        uint256 fromEid = vm.parseJsonUint(cfg, string.concat(from, ".eid"));
        uint256 toEid = vm.parseJsonUint(cfg, string.concat(to, ".eid"));
        Lane[] memory lanes = _readLanes(cfg, from);
        for (uint256 i = 0; i < lanes.length; ++i) {
            if (lanes[i].eid != toEid) {
                if (!lanes[i].closed) _checkUncontrolledSource(cfg, from, i, lanes[i]);
                continue;
            }
            Lane memory other = _findLane(_readLanes(cfg, to), fromEid);
            require(other.closed == lanes[i].closed, "a lane is closed on one side only");
            require(
                lanes[i].config.outboundLimit <= other.config.inboundLimit,
                string.concat("outbound limit exceeds the inbound limit at ", to)
            );
        }
    }

    /// @dev A source chain outside this rollout has no outbound limit, so its whole supply can
    /// arrive in one transfer.
    function _checkUncontrolledSource(
        string memory cfg,
        string memory chain,
        uint256 i,
        Lane memory lane
    ) private {
        string memory key = _lane(chain, i, ".uncontrolledSource");
        require(
            vm.keyExistsJson(cfg, key),
            string.concat("set uncontrolledSource for lane ", lane.name)
        );
        if (vm.parseJsonBool(cfg, string.concat(key, ".acceptSupplyAboveLimit"))) {
            console.log("WARN %s supply is not checked: accepted in config", lane.name);
            return;
        }
        uint256 supply = _remoteSupply(
            vm.parseJsonString(cfg, string.concat(key, ".rpcEnv")),
            vm.parseJsonAddress(cfg, string.concat(key, ".token"))
        );
        require(
            supply <= lane.config.inboundLimit,
            string.concat("inbound limit is below the total supply on ", lane.name)
        );
    }

    /// @dev Reads another chain with one eth_call. Unit tests override it.
    function _remoteSupply(string memory rpcEnv, address token)
        internal
        virtual
        returns (uint256)
    {
        string memory params = string.concat(
            '[{"to":"', vm.toString(token), '","data":"0x18160ddd"},"latest"]'
        );
        bytes memory ret = vm.rpc(vm.envString(rpcEnv), "eth_call", params);
        require(ret.length == 32, "no total supply at the uncontrolled source");
        return abi.decode(ret, (uint256));
    }

    /// @dev Every live peer needs a lane in the config, because the upgrade closes the others, and
    /// every open lane in the config needs a live peer.
    function _checkLivePeers(address app, Lane[] memory lanes) private view {
        for (uint32 eid = FIRST_EID; eid <= LAST_EID; ++eid) {
            if (IOwnedApp(app).peers(eid) != 0) _findLane(lanes, eid);
        }
        for (uint256 i = 0; i < lanes.length; ++i) {
            require(
                lanes[i].closed || IOwnedApp(app).peers(lanes[i].eid) != 0,
                string.concat("no live peer for open lane ", lanes[i].name)
            );
        }
    }

    function _findLane(Lane[] memory lanes, uint256 eid) private pure returns (Lane memory) {
        for (uint256 i = 0; i < lanes.length; ++i) {
            if (lanes[i].eid == eid) return lanes[i];
        }
        revert(string.concat("no lane in the config for live peer EID ", vm.toString(eid)));
    }

    /// @dev Every lane needs limits in both directions or `closed: true`.
    function _readLanes(string memory cfg, string memory chain)
        private
        view
        returns (Lane[] memory lanes)
    {
        uint256 n;
        while (vm.keyExistsJson(cfg, _lane(chain, n, ""))) ++n;
        lanes = new Lane[](n);
        for (uint256 i = 0; i < n; ++i) {
            uint256 eid = vm.parseJsonUint(cfg, _lane(chain, i, ".eid"));
            lanes[i].eid = _u32(eid);
            lanes[i].name = vm.parseJsonString(cfg, _lane(chain, i, ".name"));
            lanes[i].closed = vm.parseJsonBool(cfg, _lane(chain, i, ".closed"));
            if (lanes[i].closed) continue;
            IRateLimiter.RateLimitConfig memory config = lanes[i].config;
            config.active = true;
            config.outboundEnabled = true;
            config.inboundEnabled = true;
            (config.outboundLimit, config.outboundWindow) =
                _limit(cfg, _lane(chain, i, ".outbound"), lanes[i].name);
            (config.inboundLimit, config.inboundWindow) =
                _limit(cfg, _lane(chain, i, ".inbound"), lanes[i].name);
            if (vm.keyExistsJson(cfg, _lane(chain, i, ".composeGas"))) {
                lanes[i].composeGas = _u32(vm.parseJsonUint(cfg, _lane(chain, i, ".composeGas")));
            }
        }
    }

    function _limit(string memory cfg, string memory key, string memory name)
        private
        pure
        returns (uint96, uint32)
    {
        string memory limitText = vm.parseJsonString(cfg, string.concat(key, ".limit"));
        string memory windowText = vm.parseJsonString(cfg, string.concat(key, ".window"));
        require(
            bytes(limitText).length != 0 && bytes(windowText).length != 0,
            string.concat("set the limit and window for ", name)
        );
        uint256 limit = vm.parseUint(limitText);
        uint256 window = vm.parseUint(windowText);
        require(limit >= MIN_LIMIT, "limit is below 1 beHYPE: amounts are in wei");
        require(limit <= type(uint96).max, "limit does not fit uint96");
        require(window != 0 && window <= MAX_WINDOW, "window must be 1 second to 30 days");
        // forge-lint: disable-next-line(unsafe-typecast)
        return (uint96(limit), _u32(window));
    }

    // ---------------------------------------------------------------------------------------------
    // Module config shared by both chains
    // ---------------------------------------------------------------------------------------------

    function _laneLimits(address app, Lane[] memory lanes) private {
        for (uint256 i = 0; i < lanes.length; ++i) {
            _queueLimit(app, lanes[i].eid, lanes[i].config, lanes[i].name);
        }
    }

    /// @dev A closed rate limit still passes messages with a zero amount. A zero peer stops sends
    /// and receipts of any amount, and the owner needs one call for it.
    function _closePeers(address app, Lane[] memory lanes) private {
        for (uint256 i = 0; i < lanes.length; ++i) {
            if (!lanes[i].closed || IOwnedApp(app).peers(lanes[i].eid) == 0) continue;
            _push(
                app,
                abi.encodeCall(IOwnedApp.setPeer, (lanes[i].eid, bytes32(0))),
                string.concat("setPeer zero for closed lane ", lanes[i].name)
            );
        }
    }

    /// @dev The source chain's owner sets the gas the executor gives the destination.
    function _composeGas(address app, Lane[] memory lanes) private {
        for (uint256 i = 0; i < lanes.length; ++i) {
            if (lanes[i].composeGas == 0) continue;
            EnforcedOptionParam[] memory params = new EnforcedOptionParam[](1);
            params[0].eid = lanes[i].eid;
            params[0].msgType = SEND_AND_CALL;
            params[0].options =
                OptionsBuilder.newOptions().addExecutorLzReceiveOption(lanes[i].composeGas, 0);
            bytes memory live = IOwnedApp(app).enforcedOptions(lanes[i].eid, SEND_AND_CALL);
            if (keccak256(live) == keccak256(params[0].options)) continue;
            _push(
                app,
                abi.encodeCall(IOwnedApp.setEnforcedOptions, (params)),
                string.concat("setEnforcedOptions compose gas for ", lanes[i].name)
            );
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

    /// @dev The escrow goes first, because the mode setter requires it. The credit redirect reads
    /// this contract's own allowlist.
    function _escrowAndMode(
        string memory cfg,
        string memory chain,
        address app,
        address token
    ) private {
        address escrow = vm.parseJsonAddress(cfg, string.concat(chain, ".escrow"));
        require(escrow != app && escrow != token, "escrow must not be the OFT, adapter or token");
        require(escrow.code.length != 0, "escrow has no code on this chain");
        uint256 mode = _modeId(vm.parseJsonString(cfg, string.concat(chain, ".allowlistMode")));
        if (mode == 2) {
            (bool counted, uint256 count) =
                _readUint(app, abi.encodeWithSignature("whitelistedCount()"));
            require(counted && count != 0, "Whitelist mode with an empty whitelist blocks everyone");
        }

        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("creditRedirectConfig()"));
        if (!ok || keccak256(ret) != keccak256(abi.encode(app, escrow))) {
            _push(
                app,
                abi.encodeWithSignature("setCreditRedirectConfig((address,address))", app, escrow),
                "setCreditRedirectConfig"
            );
        }
        (bool hasMode, uint256 live) = _readUint(app, abi.encodeWithSignature("allowlistMode()"));
        if (hasMode && live == mode) return;
        // forge-lint: disable-next-line(unsafe-typecast)
        bytes memory data = abi.encodeWithSignature("setAllowlistMode(uint8)", uint8(mode));
        _push(app, data, "setAllowlistMode");
    }

    function _modeId(string memory value) private pure returns (uint256) {
        bytes32 h = keccak256(bytes(value));
        if (h == keccak256("Blacklist")) return 1;
        if (h == keccak256("Whitelist")) return 2;
        revert("allowlistMode must be Blacklist or Whitelist");
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    /// @dev Deploys this commit's build on the local fork and compares the code. UUPSUpgradeable
    /// stores its own address in the code, so the local address is replaced first.
    function _requireLocalBuild(address impl, bytes memory creation) private {
        address local;
        assembly ("memory-safe") {
            local := create(0, add(creation, 32), mload(creation))
        }
        require(local != address(0), "the local build did not deploy");
        bytes memory code = local.code;
        for (uint256 i = 32; i <= code.length; ++i) {
            assembly ("memory-safe") {
                let word := mload(add(code, i))
                if eq(shr(96, word), local) {
                    mstore(add(code, i), or(shl(96, impl), shr(160, shl(160, word))))
                }
            }
        }
        require(
            keccak256(code) == impl.codehash,
            string.concat("implementation differs from a local build: ", vm.toString(impl))
        );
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

    function _u32(uint256 value) private pure returns (uint32) {
        require(value <= type(uint32).max, "value does not fit uint32");
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint32(value);
    }

    function _lane(string memory chain, uint256 i, string memory field)
        private
        pure
        returns (string memory)
    {
        return string.concat(chain, ".lanes[", vm.toString(i), "]", field);
    }
}
