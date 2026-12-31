// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseTest, BeHYPE, BeHYPEOFT, BeHYPEOFTAdapter, UUPSProxy} from "test/Base.t.sol";
import {BeHYPETimelock} from "src/BeHYPETimelock.sol";
import {OFTControls} from "src/OFTControls.sol";
import {UpgradeBatch} from "script/oft-controls/UpgradeBatch.s.sol";
import {OFTControlsBatchBuilder} from "script/oft-controls/OFTControlsBatchBuilder.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";

contract UpgradeBatchHarness is UpgradeBatch {
    string private _outDir;
    uint256 public remoteSupply = 2.6 ether;

    constructor(string memory outDir) {
        _outDir = outDir;
    }

    function setRemoteSupply(uint256 supply) external {
        remoteSupply = supply;
    }

    function _remoteSupply(string memory, address) internal view override returns (uint256) {
        return remoteSupply;
    }

    function _out() internal view override returns (string memory) {
        return _outDir;
    }
}

/// @dev Offline tests for the upgrade batch: a local RoleRegistry, timelock, adapter and OFT, and a
/// config rendered from test/fixtures/oft-controls.unit.json.
contract OFTControlsBatchBuilderTest is BaseTest {
    uint32 internal constant HYPE_EID = 30367;
    uint32 internal constant OP_EID = 30111;
    uint32 internal constant SCROLL_EID = 30214;

    BeHYPEOFT internal oft;
    BeHYPETimelock internal timelock;
    address internal safe = makeAddr("safe");
    address internal opOwner = makeAddr("opOwner");
    address internal adapterImpl;
    address internal tokenImpl;
    address internal oftImpl;
    string internal template;
    string[] internal keys;
    mapping(string key => string value) internal values;

    function setUp() public override {
        super.setUp();
        vm.etch(safe, hex"00");
        address[] memory proposers = new address[](1);
        proposers[0] = safe;
        timelock = new BeHYPETimelock(1800, proposers, proposers, address(0));
        vm.prank(admin);
        roleRegistry.transferOwnership(address(timelock));
        vm.prank(address(timelock));
        roleRegistry.acceptOwnership();

        adapterImpl = address(new BeHYPEOFTAdapter(address(beHYPE), address(lzEndpoint)));
        tokenImpl = address(new BeHYPE());
        oftImpl = address(new BeHYPEOFT(address(lzEndpoint)));
        bytes memory init = abi.encodeCall(BeHYPEOFT.initialize, ("beHYPE", "beHYPE", opOwner));
        address live = address(new BeHYPEOFT(address(lzEndpoint)));
        oft = BeHYPEOFT(address(new UUPSProxy(live, init)));

        bytes32 peer = bytes32(uint256(1));
        vm.startPrank(guardian);
        beHYPEOFTAdapter.setPeer(OP_EID, peer);
        beHYPEOFTAdapter.setPeer(SCROLL_EID, peer);
        vm.stopPrank();
        vm.startPrank(opOwner);
        oft.setPeer(HYPE_EID, peer);
        oft.setRole(pauser, 1, true);
        vm.stopPrank();
        _defaults();
    }

    // ---------------------------------------------------------------------------------------------
    // The full run
    // ---------------------------------------------------------------------------------------------

    function test_HyperEVM_RunConfiguresAdapterAndWritesBundles() public {
        UpgradeBatchHarness batch = _batch("hyperevm-run");
        batch.runHyperEVM(_cfg(), adapterImpl, tokenImpl);
        assertTrue(vm.exists("cache/oft-controls-test/hyperevm-run/hyperevm-timelock-schedule.json"));
        assertTrue(vm.exists("cache/oft-controls-test/hyperevm-run/hyperevm-timelock-execute.json"));
        assertFalse(vm.exists("cache/oft-controls-test/hyperevm-run/hyperevm-adapter-owner.json"));

        BeHYPEOFTAdapter adapter = beHYPEOFTAdapter;
        assertEq(_getProxyImplementation(address(adapter)), adapterImpl);
        assertEq(_getProxyImplementation(address(beHYPE)), tokenImpl);
        assertEq(beHYPE.oftAdapter(), address(adapter));
        _assertLaunchState(OFTControls(address(adapter)), OP_EID);
        IRateLimiter.RateLimit memory limit = adapter.rateLimits(adapter.AGGREGATE_INBOUND_ID());
        assertEq(limit.inboundLimit, 1_100 ether);
        vm.prank(safe);
        adapter.setLanePaused(OP_EID, true);
        vm.prank(pauser);
        adapter.pauseBridge();
    }

    function test_Optimism_RunConfiguresOFTAndWritesBundle() public {
        _batch("optimism-run").runOptimism(_cfg(), oftImpl);
        string memory path = "cache/oft-controls-test/optimism-run/optimism-owner.json";
        assertEq(vm.parseJsonAddress(vm.readFile(path), ".safeAddress"), opOwner);
        assertEq(_getProxyImplementation(address(oft)), oftImpl);
        _assertLaunchState(OFTControls(address(oft)), HYPE_EID);
        assertEq(oft.roleHolders(1).length, 2, "both pausers hold the role");
        vm.prank(safe);
        oft.setLanePaused(HYPE_EID, true);
    }

    /// @dev The Blacklist mode is on with an empty list and the escrow set.
    function _assertLaunchState(OFTControls control, uint32 eid) internal view {
        assertEq(uint8(control.allowlistMode()), uint8(IAllowlist.AllowlistMode.Blacklist));
        assertEq(control.blacklistedCount(), 0);
        assertEq(control.creditRedirectConfig().escrow, safe);
        assertEq(control.rateLimits(eid).inboundLimit, 1_000 ether);
        assertEq(control.rateLimits(eid).outboundLimit, 1_000 ether);
    }

    function test_FailedBuildRemovesEarlierBundles() public {
        UpgradeBatchHarness batch = _batch("stale");
        string[4] memory files = [
            "hyperevm-timelock-schedule.json",
            "hyperevm-timelock-execute.json",
            "hyperevm-adapter-owner.json",
            "optimism-owner.json"
        ];
        vm.createDir("cache/oft-controls-test/stale", true);
        for (uint256 i = 0; i < files.length; ++i) {
            vm.writeFile(string.concat("cache/oft-controls-test/stale/", files[i]), "old");
        }
        string memory cfg = _cfg();
        vm.expectRevert();
        batch.runHyperEVM(cfg, address(oft), tokenImpl);
        vm.expectRevert();
        batch.runOptimism(cfg, address(beHYPE));
        for (uint256 i = 0; i < files.length; ++i) {
            assertFalse(vm.exists(string.concat("cache/oft-controls-test/stale/", files[i])));
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Implementations
    // ---------------------------------------------------------------------------------------------

    function test_Implementation_MustMatchLocalBuild() public {
        address wrongToken = address(new BeHYPEOFTAdapter(address(oft), address(lzEndpoint)));
        address wrongEndpoint = address(new BeHYPEOFT(makeAddr("endpoint")));
        _expectHyperEVM(_differs(wrongToken), wrongToken, tokenImpl);
        _expectHyperEVM(_differs(oftImpl), oftImpl, tokenImpl);
        _expectHyperEVM(_differs(adapterImpl), adapterImpl, adapterImpl);
        _expectHyperEVM(_differs(user), user, tokenImpl);
        _expectOptimism(_differs(wrongEndpoint), wrongEndpoint);
        _expectOptimism(_differs(adapterImpl), adapterImpl);
    }

    /// @dev One changed byte is enough: an implementation from another commit differs somewhere.
    function test_Implementation_OneChangedByteReverts() public {
        bytes memory code = oftImpl.code;
        code[code.length / 2] ^= 0x01;
        vm.etch(oftImpl, code);
        _expectOptimism(_differs(oftImpl), oftImpl);
    }

    function _differs(address impl) internal pure returns (string memory) {
        return string.concat("implementation differs from a local build: ", vm.toString(impl));
    }

    // ---------------------------------------------------------------------------------------------
    // Roles
    // ---------------------------------------------------------------------------------------------

    function test_MessageOperator_MustBeContract() public {
        _set("@HYPE_OPERATOR", vm.toString(user));
        _expectHyperEVM("a MESSAGE_OPERATOR holder must be a contract");
        _defaults();
        _set("@OP_OPERATOR", vm.toString(user));
        _expectOptimism("a MESSAGE_OPERATOR holder must be a contract");
    }

    function test_Pauser_LastOneCannotBeRevoked() public {
        _set("@HYPE_PAUSERS", "");
        _set("@OP_PAUSERS", "");
        _set("@HYPE_REVOKES", _quoted(pauser));
        _set("@OP_REVOKES", _quoted(pauser));
        _expectHyperEVM("the batch would leave no pauser on .hyperEVM");
        _expectOptimism("the batch would leave no pauser on .optimism");

        // The same revokes pass when the batch also grants the role to the Safe.
        _set("@HYPE_PAUSERS", _quoted(safe));
        _set("@OP_PAUSERS", _quoted(safe));
        _batch("replace-pauser").runHyperEVM(_cfg(), adapterImpl, tokenImpl);
        _batch("replace-pauser").runOptimism(_cfg(), oftImpl);
        assertEq(oft.roleHolders(1).length, 1);
        assertEq(roleRegistry.roleHolders(roleRegistry.PROTOCOL_PAUSER())[0], safe);
    }

    function test_Pauser_RevokedOnAdapterDoesNotCount() public {
        vm.prank(guardian);
        beHYPEOFTAdapter.revokePauser(pauser);
        _set("@HYPE_PAUSERS", "");
        _expectHyperEVM("the batch would leave no pauser on .hyperEVM");
    }

    function test_ListedRoles_UnknownLiveHolderReverts() public {
        for (uint256 id = 3; id <= 5; ++id) {
            vm.prank(opOwner);
            oft.setRole(user, id, true);
            string[3] memory names = ["BLACKLISTER", "WHITELISTER", "MESSAGE_OPERATOR"];
            _expectOptimism(_unknownHolder(names[id - 3]));
            vm.prank(opOwner);
            oft.setRole(user, id, false);
        }
        vm.prank(address(timelock));
        roleRegistry.grantRole(keccak256("OFT_BLACKLISTER"), user);
        _expectHyperEVM(_unknownHolder("OFT_BLACKLISTER"));
    }

    function _unknownHolder(string memory name) internal view returns (string memory) {
        return string.concat("a holder of ", name, " is not in the config: ", vm.toString(user));
    }

    // ---------------------------------------------------------------------------------------------
    // Escrow and mode
    // ---------------------------------------------------------------------------------------------

    function test_Escrow_MustBeAnotherContract() public {
        _set("@HYPE_ESCROW", vm.toString(user));
        _expectHyperEVM("escrow has no code on this chain");
        string memory invalid = "escrow must not be the OFT, adapter or token";
        _set("@HYPE_ESCROW", vm.toString(address(beHYPEOFTAdapter)));
        _expectHyperEVM(invalid);
        _set("@HYPE_ESCROW", vm.toString(address(beHYPE)));
        _expectHyperEVM(invalid);
        _set("@OP_ESCROW", vm.toString(user));
        _expectOptimism("escrow has no code on this chain");
        _set("@OP_ESCROW", vm.toString(address(oft)));
        _expectOptimism(invalid);
    }

    function test_Mode_EscrowComesFirst() public {
        (OFTControlsBatchBuilder.Call[] memory calls,) =
            _batch("mode").buildOptimism(_cfg(), oftImpl);
        uint256 n = calls.length;
        assertEq(bytes4(calls[n - 2].data), OFTControls.setCreditRedirectConfig.selector);
        assertEq(bytes4(calls[n - 1].data), OFTControls.setAllowlistMode.selector);
    }

    function test_Mode_WhitelistNeedsListedAccounts() public {
        _set("@MODE", "Whitelist");
        _expectOptimism("Whitelist mode with an empty whitelist blocks everyone");
        vm.startPrank(opOwner);
        oft.setRole(safe, 4, true);
        vm.stopPrank();
        IAllowlist.SetAllowlistParam[] memory p = new IAllowlist.SetAllowlistParam[](1);
        p[0] = IAllowlist.SetAllowlistParam(safe, true);
        vm.prank(safe);
        oft.setWhitelisted(p);
        _batch("whitelist").runOptimism(_cfg(), oftImpl);
        assertEq(uint8(oft.allowlistMode()), uint8(IAllowlist.AllowlistMode.Whitelist));

        _set("@MODE", "Open");
        _expectOptimism("allowlistMode must be Blacklist or Whitelist");
    }

    // ---------------------------------------------------------------------------------------------
    // Limits and lanes
    // ---------------------------------------------------------------------------------------------

    function test_Limits_OutboundMustFitOtherSide() public {
        _set("@OP_OUT", "1000000000000000000001");
        _expectOptimism("outbound limit exceeds the inbound limit at .hyperEVM");
        _expectHyperEVM("outbound limit exceeds the inbound limit at .hyperEVM");
        _defaults();
        _set("@HYPE_OUT", "1000000000000000000001");
        _expectHyperEVM("outbound limit exceeds the inbound limit at .optimism");
    }

    function test_Limits_AggregateMustCoverEachLane() public {
        _set("@AGGREGATE", "999000000000000000000");
        _expectHyperEVM("aggregate inbound limit is below lane optimism");
        _expectOptimism("aggregate inbound limit is below lane optimism");
    }

    function test_Limits_WindowAndAmountRange() public {
        string[3] memory windows = ["0", "2592001", "4294967295"];
        for (uint256 i = 0; i < windows.length; ++i) {
            _set("@WINDOW", windows[i]);
            _expectHyperEVM("window must be 1 second to 30 days");
        }
        _set("@WINDOW", "2592000");
        _batch("window").buildHyperEVM(_cfg(), adapterImpl, tokenImpl);
        _set("@HYPE_IN", "1000");
        _expectHyperEVM("limit is below 1 beHYPE: amounts are in wei");
        _set("@HYPE_IN", "79228162514264337593543950336");
        _expectHyperEVM("limit does not fit uint96");
        _set("@HYPE_IN", "");
        _expectHyperEVM("set the limit and window for optimism");
    }

    function test_Lanes_LivePeerMustBeInConfig() public {
        vm.prank(guardian);
        beHYPEOFTAdapter.setPeer(30184, bytes32(uint256(1)));
        _expectHyperEVM("no lane in the config for live peer EID 30184");
        vm.prank(opOwner);
        oft.setPeer(30999, bytes32(uint256(1)));
        _expectOptimism("no lane in the config for live peer EID 30999");
    }

    function test_Lanes_OpenLaneNeedsLivePeer() public {
        vm.prank(opOwner);
        oft.setPeer(HYPE_EID, bytes32(0));
        _expectOptimism("no live peer for open lane hyperEVM");
    }

    /// @dev 30111 typed as 30110: the config no longer has a lane pair for Optimism.
    function test_Lanes_MistypedEidReverts() public {
        _set("@HYPE_LANE_EID", "30110");
        _expectHyperEVM("set uncontrolledSource for lane optimism");
    }

    function test_UncontrolledSource_SupplyMustFitInboundLimit() public {
        UpgradeBatchHarness batch = _batch("supply");
        batch.setRemoteSupply(100 ether + 1);
        string memory cfg = _cfg();
        vm.expectRevert("inbound limit is below the total supply on scroll");
        batch.buildHyperEVM(cfg, adapterImpl, tokenImpl);

        _set("@ACCEPT", "true");
        batch.buildHyperEVM(_cfg(), adapterImpl, tokenImpl);
        _set("@SOURCE", "other");
        _expectHyperEVM("set uncontrolledSource for lane scroll");
    }

    function test_ClosedLane_SetsPeerToZero() public {
        _set("@SCROLL_CLOSED", "true");
        UpgradeBatchHarness batch = _batch("closed");
        batch.runHyperEVM(_cfg(), adapterImpl, tokenImpl);
        assertEq(beHYPEOFTAdapter.peers(SCROLL_EID), bytes32(0));
        assertNotEq(beHYPEOFTAdapter.peers(OP_EID), bytes32(0));
        string memory path = "cache/oft-controls-test/closed/hyperevm-adapter-owner.json";
        assertEq(vm.parseJsonAddress(vm.readFile(path), ".safeAddress"), guardian);

        _set("@OP_CLOSED", "true");
        _expectOptimism("a lane is closed on one side only");
        _set("@HYPE_CLOSED", "true");
        batch.runOptimism(_cfg(), oftImpl);
        assertEq(oft.peers(HYPE_EID), bytes32(0));
    }

    function test_ComposeGas_RaisesOnlyComposeOption() public {
        _set("@COMPOSE_GAS", "200000");
        UpgradeBatchHarness batch = _batch("compose-gas");
        batch.runOptimism(_cfg(), oftImpl);
        bytes memory expected = hex"00030100110100000000000000000000000000030d40";
        assertEq(oft.enforcedOptions(HYPE_EID, 2), expected);
        assertEq(oft.enforcedOptions(HYPE_EID, 1), "");
        (OFTControlsBatchBuilder.Call[] memory calls,) = batch.buildOptimism(_cfg(), oftImpl);
        assertEq(calls.length, 0);
    }

    /// @dev A later run with a new limit sends that one change.
    function test_Rebuild_SendsOnlyTheChange() public {
        UpgradeBatchHarness batch = _batch("rebuild");
        batch.runOptimism(_cfg(), oftImpl);
        _set("@OP_OUT", "900000000000000000000");
        (OFTControlsBatchBuilder.Call[] memory calls,) = batch.buildOptimism(_cfg(), oftImpl);
        assertEq(calls.length, 1);
        assertEq(bytes4(calls[0].data), IRateLimiter.setRateLimitConfigs.selector);
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _batch(string memory dir) internal returns (UpgradeBatchHarness) {
        return new UpgradeBatchHarness(string.concat("cache/oft-controls-test/", dir, "/"));
    }

    function _expectHyperEVM(string memory reason) internal {
        _expectHyperEVM(reason, adapterImpl, tokenImpl);
    }

    function _expectHyperEVM(string memory reason, address adapter, address token) internal {
        UpgradeBatchHarness batch = _batch("unused");
        string memory cfg = _cfg();
        vm.expectRevert(bytes(reason));
        batch.buildHyperEVM(cfg, adapter, token);
    }

    function _expectOptimism(string memory reason) internal {
        _expectOptimism(reason, oftImpl);
    }

    function _expectOptimism(string memory reason, address impl) internal {
        UpgradeBatchHarness batch = _batch("unused");
        string memory cfg = _cfg();
        vm.expectRevert(bytes(reason));
        batch.buildOptimism(cfg, impl);
    }

    function _set(string memory key, string memory value) internal {
        values[key] = value;
    }

    function _quoted(address account) internal pure returns (string memory) {
        return string.concat('"', vm.toString(account), '"');
    }

    function _cfg() internal view returns (string memory cfg) {
        cfg = template;
        for (uint256 i = 0; i < keys.length; ++i) {
            cfg = vm.replace(cfg, keys[i], values[keys[i]]);
        }
    }

    function _add(string memory key, string memory value) internal {
        keys.push(key);
        values[key] = value;
    }

    function _defaults() internal {
        delete keys;
        template = vm.readFile("test/fixtures/oft-controls.unit.json");
        _add("@ADAPTER", vm.toString(address(beHYPEOFTAdapter)));
        _add("@TOKEN", vm.toString(address(beHYPE)));
        _add("@REGISTRY", vm.toString(address(roleRegistry)));
        _add("@TIMELOCK", vm.toString(address(timelock)));
        _add("@PROPOSER", vm.toString(safe));
        _add("@SAFE", vm.toString(safe));
        _add("@OFT", vm.toString(address(oft)));
        _add("@HYPE_ESCROW", vm.toString(safe));
        _add("@OP_ESCROW", vm.toString(safe));
        _add("@HYPE_OPERATOR", vm.toString(safe));
        _add("@OP_OPERATOR", vm.toString(safe));
        _add("@HYPE_PAUSERS", _quoted(safe));
        _add("@OP_PAUSERS", string.concat(_quoted(safe), ",", _quoted(pauser)));
        _add("@HYPE_REVOKES", "");
        _add("@OP_REVOKES", "");
        _add("@MODE", "Blacklist");
        _add("@AGGREGATE", "1100000000000000000000");
        _add("@HYPE_LANE_EID", "30111");
        _add("@HYPE_CLOSED", "false");
        _add("@OP_CLOSED", "false");
        _add("@SCROLL_CLOSED", "false");
        _add("@HYPE_OUT", "1000000000000000000000");
        _add("@HYPE_IN", "1000000000000000000000");
        _add("@OP_OUT", "1000000000000000000000");
        _add("@OP_IN", "1000000000000000000000");
        _add("@WINDOW", "86400");
        _add("@SOURCE", "uncontrolledSource");
        _add("@ACCEPT", "false");
        _add("@COMPOSE_GAS", "0");
    }
}
