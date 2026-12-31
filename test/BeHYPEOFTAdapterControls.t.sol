// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseTest, BeHYPEOFTAdapter, IRoleRegistry} from "test/Base.t.sol";
import {LanePause} from "src/LanePause.sol";
import {OFTControls} from "src/OFTControls.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {
    ICreditRedirect
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {SendParam, MessagingFee} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {ControlsEndpointMock} from "test/mock/ControlsEndpointMock.sol";

/// @dev Unit tests for the adapter: RoleRegistry role mapping, the RoleRegistry owner as module
/// admin, and the aggregate inbound limit.
contract BeHYPEOFTAdapterControlsTest is BaseTest {
    uint32 internal constant OP_EID = 30111;
    uint32 internal constant SCROLL_EID = 30214;

    BeHYPEOFTAdapter internal adapter;
    uint256 internal aggregateId;
    address internal operator = makeAddr("operator");
    address internal lister = makeAddr("lister");
    address internal escrowAccount = makeAddr("escrow");
    bytes32 internal peer = bytes32(uint256(uint160(makeAddr("peer"))));
    uint64 internal inboundNonce;

    function setUp() public override {
        super.setUp();
        adapter = beHYPEOFTAdapter;
        aggregateId = adapter.AGGREGATE_INBOUND_ID();
        vm.etch(address(lzEndpoint), address(new ControlsEndpointMock()).code);

        vm.startPrank(admin);
        roleRegistry.grantRole(adapter.OFT_MESSAGE_OPERATOR(), operator);
        roleRegistry.grantRole(adapter.OFT_BLACKLISTER(), lister);
        roleRegistry.grantRole(adapter.OFT_WHITELISTER(), lister);
        adapter.setRateLimitConfigs(_limit(OP_EID, 100 ether, 100 ether));
        adapter.setRateLimitConfigs(_limit(SCROLL_EID, 100 ether, 100 ether));
        adapter.setRateLimitConfigs(_limit(aggregateId, 0, 150 ether));
        vm.stopPrank();

        vm.startPrank(guardian);
        adapter.setPeer(OP_EID, peer);
        adapter.setPeer(SCROLL_EID, peer);
        vm.stopPrank();

        _mintTokens(address(adapter), 1_000 ether);
        _mintTokens(user, 100 ether);
        vm.prank(user);
        beHYPE.approve(address(adapter), type(uint256).max);
    }

    function test_Storage_RoleRegistryStaysInSlotZero() public view {
        assertEq(
            vm.load(address(adapter), bytes32(0)), bytes32(uint256(uint160(address(roleRegistry))))
        );
        for (uint256 slot = 1; slot < 8; ++slot) {
            assertEq(vm.load(address(adapter), bytes32(slot)), bytes32(0));
        }
    }

    function test_AggregateId_IsOutsideEidRange() public view {
        assertGt(aggregateId, type(uint32).max);
        assertNotEq(aggregateId, adapter.GLOBAL_STATE_ID());
    }

    function test_Defaults_SendAndReceiveWork() public {
        _send(user, 10 ether, OP_EID);
        _receive(OP_EID, user2, 5 ether);
        assertEq(beHYPE.balanceOf(user2), 5 ether);
    }

    function test_Receive_ZeroRecipientGoesToDeadAddress() public {
        _receive(OP_EID, address(0), 5 ether);
        assertEq(beHYPE.balanceOf(address(0xdead)), 5 ether);
        assertEq(beHYPE.balanceOf(address(adapter)), 995 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // Roles
    // ---------------------------------------------------------------------------------------------

    function test_Admin_IsRoleRegistryOwner() public {
        vm.startPrank(guardian);
        vm.expectRevert(IRoleRegistry.OnlyProtocolUpgrader.selector);
        adapter.setRateLimitConfigs(_limit(OP_EID, 1, 1));
        vm.expectRevert(IRoleRegistry.OnlyProtocolUpgrader.selector);
        adapter.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.expectRevert(IRoleRegistry.OnlyProtocolUpgrader.selector);
        adapter.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(adapter), escrowAccount)
        );
        vm.expectRevert(IRoleRegistry.OnlyProtocolUpgrader.selector);
        adapter.setRateLimitGlobalConfig(IRateLimiter.RateLimitGlobalConfig(false, true));
        vm.expectRevert(IRoleRegistry.OnlyProtocolUpgrader.selector);
        adapter.checkpointRateLimits(new uint256[](0));
        vm.stopPrank();
    }

    function test_Roles_LanePauseUsesProtocolPauserAndGuardian() public {
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        vm.prank(guardian);
        adapter.setLanePaused(OP_EID, true);
        vm.prank(pauser);
        adapter.setLanePaused(OP_EID, true);
        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, OP_EID));
        _send(user, 1 ether, OP_EID);
        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, OP_EID));
        _receive(OP_EID, user2, 1 ether);
        _send(user, 1 ether, SCROLL_EID);

        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        vm.prank(pauser);
        adapter.setLanePaused(OP_EID, false);
        vm.prank(guardian);
        adapter.setLanePaused(OP_EID, false);
        _send(user, 1 ether, OP_EID);
    }

    function test_Roles_ListsAndMessageOperations() public {
        Origin memory origin = Origin(OP_EID, peer, 1);
        vm.startPrank(guardian);
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.nilify(origin, bytes32(0));
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.setBlacklisted(_params(user));
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.setWhitelisted(_params(user));
        vm.stopPrank();

        vm.prank(operator);
        adapter.nilify(origin, bytes32(0));
        vm.prank(lister);
        adapter.setBlacklisted(_params(user));
        assertTrue(adapter.isBlacklisted(user));
    }

    // ---------------------------------------------------------------------------------------------
    // F11 pauser revoke
    // ---------------------------------------------------------------------------------------------

    function test_RevokePauser_OnlyGuardian() public {
        address[4] memory callers = [pauser, operator, lister, user];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
            vm.prank(callers[i]);
            adapter.revokePauser(pauser);
        }
        vm.expectEmit(address(adapter));
        emit BeHYPEOFTAdapter.PauserRevoked(pauser);
        vm.prank(guardian);
        adapter.revokePauser(pauser);
        assertTrue(adapter.isPauserRevoked(pauser));
    }

    function test_RevokePauser_BlocksGlobalAndLanePause() public {
        address otherPauser = makeAddr("otherPauser");
        bytes32 pauserRole = roleRegistry.PROTOCOL_PAUSER();
        vm.prank(admin);
        roleRegistry.grantRole(pauserRole, otherPauser);
        vm.prank(guardian);
        adapter.revokePauser(pauser);

        vm.startPrank(pauser);
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.pauseBridge();
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.setLanePaused(OP_EID, true);
        vm.stopPrank();
        assertTrue(roleRegistry.hasRole(pauserRole, pauser), "RoleRegistry is untouched");

        vm.startPrank(otherPauser);
        adapter.pauseBridge();
        adapter.setLanePaused(OP_EID, true);
        vm.stopPrank();
        vm.startPrank(guardian);
        adapter.unpauseBridge();
        adapter.setLanePaused(OP_EID, false);
        vm.stopPrank();
        vm.prank(operator);
        adapter.nilify(Origin(OP_EID, peer, 1), bytes32(0));
        vm.prank(lister);
        adapter.setBlacklisted(_params(user));
        assertTrue(adapter.isBlacklisted(user));
    }

    function test_RevokePauser_RevertsForNonPauser() public {
        vm.startPrank(guardian);
        vm.expectRevert(abi.encodeWithSelector(BeHYPEOFTAdapter.NotPauser.selector, user));
        adapter.revokePauser(user);
        adapter.revokePauser(pauser);
        vm.expectRevert(abi.encodeWithSelector(BeHYPEOFTAdapter.NotPauser.selector, pauser));
        adapter.revokePauser(pauser);
        vm.stopPrank();
    }

    function test_RestorePauser_OnlyAdminRestores() public {
        vm.expectRevert(
            abi.encodeWithSelector(BeHYPEOFTAdapter.PauserNotRevoked.selector, pauser)
        );
        vm.prank(admin);
        adapter.restorePauser(pauser);
        vm.prank(guardian);
        adapter.revokePauser(pauser);

        address[3] memory callers = [guardian, pauser, user];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.expectRevert(IRoleRegistry.OnlyProtocolUpgrader.selector);
            vm.prank(callers[i]);
            adapter.restorePauser(pauser);
        }
        vm.expectEmit(address(adapter));
        emit BeHYPEOFTAdapter.PauserRestored(pauser);
        vm.prank(admin);
        adapter.restorePauser(pauser);
        assertFalse(adapter.isPauserRevoked(pauser));

        vm.startPrank(pauser);
        adapter.pauseBridge();
        adapter.setLanePaused(OP_EID, true);
        vm.stopPrank();
        assertTrue(adapter.paused());
    }

    /// @dev The revocation mapping lives in its own ERC-7201 namespace, so slot 0 and the
    /// sequential slots after it stay as they were.
    function test_Storage_RevokedPausersUseNamespace() public {
        bytes32 root = keccak256(
            abi.encode(uint256(keccak256("etherfi.storage.BeHYPEOFTAdapter.RevokedPausers")) - 1)
        ) & ~bytes32(uint256(0xff));
        assertEq(root, 0x160cb7cd1c4cf71c5d942ebf5738f67351e613fff921ef12145f8b2fa4da5300);
        vm.prank(guardian);
        adapter.revokePauser(pauser);
        bytes32 entry = keccak256(abi.encode(pauser, root));
        assertEq(vm.load(address(adapter), entry), bytes32(uint256(1)));
        test_Storage_RoleRegistryStaysInSlotZero();
    }

    // ---------------------------------------------------------------------------------------------
    // F3 and F4 on the lockbox
    // ---------------------------------------------------------------------------------------------

    function test_Blacklist_BlocksSenderAndEscrowsUnlocks() public {
        vm.startPrank(admin);
        adapter.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(adapter), escrowAccount)
        );
        adapter.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
        vm.startPrank(lister);
        adapter.setBlacklisted(_params(user));
        adapter.setBlacklisted(_params(user2));
        vm.stopPrank();

        vm.expectRevert(
            abi.encodeWithSelector(
                IAllowlist.NotAllowlisted.selector, user, IAllowlist.AllowlistMode.Blacklist
            )
        );
        _send(user, 1 ether, OP_EID);
        _receive(OP_EID, user2, 3 ether);
        assertEq(beHYPE.balanceOf(user2), 0);
        assertEq(beHYPE.balanceOf(escrowAccount), 3 ether);
    }

    function test_AllowlistMode_NeedsEscrow() public {
        vm.startPrank(admin);
        vm.expectRevert(OFTControls.CreditRedirectNotSet.selector);
        adapter.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        adapter.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(adapter), escrowAccount)
        );
        adapter.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
    }

    function test_CreditRedirect_RejectsAdapterAndLockedToken() public {
        address[2] memory invalid = [address(adapter), address(beHYPE)];
        for (uint256 i = 0; i < invalid.length; ++i) {
            vm.expectRevert(OFTControls.InvalidEscrow.selector);
            vm.prank(admin);
            adapter.setCreditRedirectConfig(
                ICreditRedirect.CreditRedirectConfig(address(adapter), invalid[i])
            );
        }
    }

    // ---------------------------------------------------------------------------------------------
    // F7 lane limits and F10 aggregate inbound
    // ---------------------------------------------------------------------------------------------

    function test_LaneLimits_OnLockbox() public {
        vm.prank(admin);
        adapter.setRateLimitConfigs(_limit(OP_EID, 5 ether, 2 ether));
        _send(user, 5 ether, OP_EID);
        vm.expectRevert(_exceeded(0, 1 ether));
        _send(user, 1 ether, OP_EID);
        _receive(OP_EID, user2, 2 ether);
        vm.expectRevert(_exceeded(0, 1 ether));
        _receive(OP_EID, user2, 1 ether);
    }

    function test_AggregateInbound_LimitsAllLanesTogether() public {
        _receive(OP_EID, user2, 100 ether);
        vm.expectRevert(_exceeded(50 ether, 60 ether));
        _receive(SCROLL_EID, user2, 60 ether);
        _receive(SCROLL_EID, user2, 50 ether);
        (,, uint256 used, uint256 available) = adapter.getRateLimitUsages(aggregateId);
        assertEq(used, 150 ether);
        assertEq(available, 0);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _receive(SCROLL_EID, user2, 50 ether);
    }

    function test_AggregateInbound_DoesNotLimitSends() public {
        vm.prank(admin);
        adapter.setRateLimitConfigs(_limit(aggregateId, 0, 1 ether));
        _send(user, 50 ether, OP_EID);
    }

    /// @dev An inactive aggregate config closes every inbound lane, so the upgrade batch sets it.
    function test_AggregateInbound_UnconfiguredClosesReceives() public {
        IRateLimiter.SetRateLimitConfigParam[] memory off = _limit(aggregateId, 0, 0);
        off[0].config.active = false;
        vm.prank(admin);
        adapter.setRateLimitConfigs(off);
        vm.expectRevert(_exceeded(0, 1 ether));
        _receive(OP_EID, user2, 1 ether);
    }

    /// @dev Global state would count each unlock on the lane and again on the aggregate id.
    function test_RateLimit_GlobalStateRejected() public {
        vm.expectRevert(OFTControls.GlobalStateNotSupported.selector);
        vm.prank(admin);
        adapter.setRateLimitGlobalConfig(IRateLimiter.RateLimitGlobalConfig(true, false));
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    /// @dev Outbound is off when `outbound` is zero, so the aggregate id only limits inbound.
    function _limit(uint256 id, uint96 outbound, uint96 inbound)
        internal
        pure
        returns (IRateLimiter.SetRateLimitConfigParam[] memory p)
    {
        p = new IRateLimiter.SetRateLimitConfigParam[](1);
        p[0] = IRateLimiter.SetRateLimitConfigParam(
            id,
            IRateLimiter.RateLimitConfig(
                true, outbound != 0, true, false, false, outbound, inbound, 1 hours, 1 hours
            )
        );
    }

    function _params(address account)
        internal
        pure
        returns (IAllowlist.SetAllowlistParam[] memory p)
    {
        p = new IAllowlist.SetAllowlistParam[](1);
        p[0] = IAllowlist.SetAllowlistParam(account, true);
    }

    function _send(address from, uint256 amount, uint32 dstEid) internal {
        SendParam memory param =
            SendParam(dstEid, bytes32(uint256(uint160(from))), amount, amount, "", "", "");
        vm.prank(from);
        adapter.send{value: 0.01 ether}(param, MessagingFee(0.01 ether, 0), from);
    }

    function _receive(uint32 srcEid, address to, uint256 amount) internal {
        bytes memory message =
            abi.encodePacked(bytes32(uint256(uint160(to))), uint64(amount / 1e12));
        ++inboundNonce;
        vm.prank(address(lzEndpoint));
        adapter.lzReceive(
            Origin(srcEid, peer, inboundNonce),
            bytes32(uint256(inboundNonce)),
            message,
            address(0),
            ""
        );
    }

    function _exceeded(uint256 available, uint256 requested) internal pure returns (bytes memory) {
        bytes4 selector = IRateLimiter.RateLimitExceeded.selector;
        return abi.encodeWithSelector(selector, available, requested);
    }
}
