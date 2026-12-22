// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseTest, BeHYPEOFTAdapter} from "test/Base.t.sol";
import {OFTControls} from "src/OFTControls.sol";
import {PausableUntil} from "src/lib/PausableUntil.sol";
import {PairwiseRateLimiter} from "src/lib/PairwiseRateLimiter.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {SendParam, MessagingFee} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {ControlsEndpointMock} from "test/mock/ControlsEndpointMock.sol";

/// @dev Unit tests for the adapter-specific controls: RoleRegistry role mapping, the aggregate
/// inbound cap and pauser revocation.
contract BeHYPEOFTAdapterControlsTest is BaseTest {
    uint32 internal constant OP_EID = 30111;
    uint32 internal constant SCROLL_EID = 30214;

    BeHYPEOFTAdapter internal adapter;
    address internal timedPauser = makeAddr("timedPauser");
    address internal emergencyGuardian = makeAddr("emergencyGuardian");
    address internal operator = makeAddr("operator");
    address internal lister = makeAddr("lister");
    address internal escrowAccount = makeAddr("escrow");
    bytes32 internal peer = bytes32(uint256(uint160(makeAddr("peer"))));
    uint64 internal inboundNonce;

    function setUp() public override {
        // A chain-like clock: the timed-pause cooldown counts from timestamp zero for a first
        // pause.
        vm.warp(1_766_000_000);
        super.setUp();
        adapter = beHYPEOFTAdapter;
        vm.etch(address(lzEndpoint), address(new ControlsEndpointMock()).code);

        vm.startPrank(admin);
        roleRegistry.grantRole(adapter.OFT_PAUSER_UNTIL(), timedPauser);
        roleRegistry.grantRole(adapter.OFT_EMERGENCY_GUARDIAN(), emergencyGuardian);
        roleRegistry.grantRole(adapter.OFT_MESSAGE_OPERATOR(), operator);
        roleRegistry.grantRole(adapter.OFT_BLACKLISTER(), lister);
        roleRegistry.grantRole(adapter.OFT_WHITELISTER(), lister);
        vm.stopPrank();

        vm.startPrank(guardian);
        adapter.setPeer(OP_EID, peer);
        adapter.setPeer(SCROLL_EID, peer);
        adapter.setPauseUntilDuration(8 hours);
        vm.stopPrank();

        _mintTokens(address(adapter), 1_000 ether);
        _mintTokens(user, 100 ether);
        vm.prank(user);
        beHYPE.approve(address(adapter), type(uint256).max);
    }

    // ---------------------------------------------------------------------------------------------
    // Storage and defaults
    // ---------------------------------------------------------------------------------------------

    function test_Storage_RoleRegistryStaysInSlotZero() public view {
        assertEq(
            vm.load(address(adapter), bytes32(0)), bytes32(uint256(uint160(address(roleRegistry))))
        );
        for (uint256 slot = 1; slot < 8; ++slot) {
            assertEq(vm.load(address(adapter), bytes32(slot)), bytes32(0));
        }
    }

    function test_Defaults_SendAndReceiveWork() public {
        _send(user, 10 ether, OP_EID);
        _receive(OP_EID, user2, 5 ether);
        assertEq(beHYPE.balanceOf(user2), 5 ether);
        assertFalse(adapter.bridgePaused());
    }

    // ---------------------------------------------------------------------------------------------
    // F6 role mapping through the RoleRegistry
    // ---------------------------------------------------------------------------------------------

    function test_Roles_TimedPauseUsesOftPauserUntil() public {
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        vm.prank(pauser);
        adapter.pauseBridgeUntil();

        vm.prank(timedPauser);
        adapter.pauseBridgeUntil();
        assertTrue(adapter.bridgePaused());

        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        vm.prank(timedPauser);
        adapter.unpauseBridgeUntil();
        vm.prank(guardian);
        adapter.unpauseBridgeUntil();
        assertFalse(adapter.bridgePaused());
    }

    function test_Roles_LanePauseUsesProtocolPauserAndGuardian() public {
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        vm.prank(timedPauser);
        adapter.setLanePaused(OP_EID, true);

        vm.prank(pauser);
        adapter.setLanePaused(OP_EID, true);
        vm.expectRevert(abi.encodeWithSelector(OFTControls.LanePaused.selector, OP_EID));
        _send(user, 1 ether, OP_EID);
        vm.expectRevert(abi.encodeWithSelector(OFTControls.LanePaused.selector, OP_EID));
        _receive(OP_EID, user2, 1 ether);
        _send(user, 1 ether, SCROLL_EID);

        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        vm.prank(pauser);
        adapter.setLanePaused(OP_EID, false);
        vm.prank(guardian);
        adapter.setLanePaused(OP_EID, false);
        _send(user, 1 ether, OP_EID);
    }

    function test_Roles_NewControlsRejectOtherRoles() public {
        Origin memory origin = Origin(OP_EID, peer, 1);
        vm.startPrank(guardian);
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.skip(origin);
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.blockPathway(OP_EID, true);
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.setBlacklisted(_params(user, true));
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.setWhitelisted(_params(user, true));
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.lowerRateLimit(OP_EID, true, 1 ether);
        vm.stopPrank();

        vm.prank(operator);
        adapter.skip(origin);
        vm.prank(emergencyGuardian);
        adapter.blockPathway(OP_EID, true);
        assertEq(
            ControlsEndpointMock(address(lzEndpoint)).receiveLibrary(address(adapter), OP_EID),
            ControlsEndpointMock(address(lzEndpoint)).blockedLibrary()
        );
    }

    function test_Roles_OwnerFunctionsRejectRoleHolders() public {
        vm.startPrank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, admin)
        );
        adapter.setRateLimit(OP_EID, true, 1 ether, 1 hours);
        vm.expectRevert(
            abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, admin)
        );
        adapter.setAggregateInboundCap(1 ether, 1 hours);
        vm.expectRevert(
            abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, admin)
        );
        adapter.setEscrow(escrowAccount);
        vm.expectRevert(
            abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, admin)
        );
        adapter.setPauseUntilDuration(1 days);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------
    // F3, F4 and F7 on the lockbox
    // ---------------------------------------------------------------------------------------------

    function test_Blacklist_BlocksSenderAndEscrowsUnlocks() public {
        vm.startPrank(guardian);
        adapter.setEscrow(escrowAccount);
        adapter.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
        vm.startPrank(lister);
        adapter.setBlacklisted(_params(user, true));
        adapter.setBlacklisted(_params(user2, true));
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

    function test_LaneRateLimits_OnLockbox() public {
        vm.startPrank(guardian);
        adapter.setRateLimit(OP_EID, false, 5 ether, 1 hours);
        adapter.setRateLimit(OP_EID, true, 2 ether, 1 hours);
        vm.stopPrank();

        _send(user, 5 ether, OP_EID);
        vm.expectRevert(PairwiseRateLimiter.OutboundRateLimitExceeded.selector);
        _send(user, 1 ether, OP_EID);

        _receive(OP_EID, user2, 2 ether);
        vm.expectRevert(PairwiseRateLimiter.InboundRateLimitExceeded.selector);
        _receive(OP_EID, user2, 1 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F10 aggregate inbound cap
    // ---------------------------------------------------------------------------------------------

    function test_AggregateInboundCap_LimitsAllLanesTogether() public {
        vm.startPrank(guardian);
        adapter.setRateLimit(OP_EID, true, 10 ether, 1 hours);
        adapter.setRateLimit(SCROLL_EID, true, 10 ether, 1 hours);
        adapter.setAggregateInboundCap(12 ether, 1 hours);
        vm.stopPrank();

        _receive(OP_EID, user2, 8 ether);
        vm.expectRevert(BeHYPEOFTAdapter.AggregateInboundCapExceeded.selector);
        _receive(SCROLL_EID, user2, 5 ether);
        _receive(SCROLL_EID, user2, 4 ether);

        (uint256 inFlight, uint256 available) = adapter.getAggregateAmountCanBeReceived();
        assertEq(inFlight, 12 ether);
        assertEq(available, 0);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _receive(SCROLL_EID, user2, 5 ether);
    }

    function test_AggregateInboundCap_DoesNotLimitSends() public {
        vm.prank(guardian);
        adapter.setAggregateInboundCap(1 ether, 1 hours);
        _send(user, 50 ether, OP_EID);
    }

    function test_AggregateInboundCap_ZeroWindowTurnsItOff() public {
        vm.startPrank(guardian);
        adapter.setAggregateInboundCap(1 ether, 1 hours);
        adapter.setAggregateInboundCap(0, 0);
        vm.stopPrank();
        _receive(OP_EID, user2, 50 ether);
        (, uint256 available) = adapter.getAggregateAmountCanBeReceived();
        assertEq(available, type(uint256).max);
    }

    function test_AggregateInboundCap_RejectsLimitWithoutWindow() public {
        vm.expectRevert(BeHYPEOFTAdapter.InvalidAggregateInboundCap.selector);
        vm.prank(guardian);
        adapter.setAggregateInboundCap(1 ether, 0);
    }

    // ---------------------------------------------------------------------------------------------
    // F9 guardian lowers a lane limit
    // ---------------------------------------------------------------------------------------------

    function test_LowerRateLimit_EmergencyGuardianDownToFloor() public {
        vm.startPrank(guardian);
        adapter.setRateLimit(OP_EID, true, 100 ether, 1 hours);
        adapter.setRateLimitFloor(OP_EID, true, 5 ether);
        vm.stopPrank();
        vm.expectRevert(PairwiseRateLimiter.InvalidRateLimit.selector);
        vm.prank(emergencyGuardian);
        adapter.lowerRateLimit(OP_EID, true, 4 ether);
        vm.prank(emergencyGuardian);
        adapter.lowerRateLimit(OP_EID, true, 5 ether);
        assertEq(adapter.rateLimits(OP_EID, true).limit, 5 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F11 pauser revocation
    // ---------------------------------------------------------------------------------------------

    function test_RevokePauser_BlocksGlobalAndLanePause() public {
        vm.expectEmit(address(adapter));
        emit BeHYPEOFTAdapter.PauserRevocationSet(pauser, false, true);
        vm.prank(guardian);
        adapter.revokePauser(pauser, false);
        assertTrue(adapter.isPauserRevoked(pauser, false));
        assertTrue(roleRegistry.hasRole(roleRegistry.PROTOCOL_PAUSER(), pauser));

        vm.startPrank(pauser);
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.pauseBridge();
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        adapter.setLanePaused(OP_EID, true);
        vm.stopPrank();

        vm.prank(guardian);
        adapter.restorePauser(pauser, false);
        vm.prank(pauser);
        adapter.pauseBridge();
        assertTrue(adapter.paused());
    }

    function test_RevokePauser_TimedOnlyBlocksTimedPause() public {
        vm.prank(guardian);
        adapter.revokePauser(timedPauser, true);
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        vm.prank(timedPauser);
        adapter.pauseBridgeUntil();
        assertFalse(adapter.isPauserRevoked(pauser, false));
        vm.prank(pauser);
        adapter.pauseBridge();
    }

    function test_RevokePauser_Reverts() public {
        vm.expectRevert(BeHYPEOFTAdapter.NotAuthorized.selector);
        vm.prank(pauser);
        adapter.revokePauser(pauser, false);

        vm.prank(guardian);
        adapter.revokePauser(pauser, false);
        vm.expectRevert(
            abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, admin)
        );
        vm.prank(admin);
        adapter.restorePauser(pauser, false);
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _params(address account, bool enabled)
        internal
        pure
        returns (IAllowlist.SetAllowlistParam[] memory p)
    {
        p = new IAllowlist.SetAllowlistParam[](1);
        p[0] = IAllowlist.SetAllowlistParam(account, enabled);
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
        vm.prank(address(lzEndpoint));
        adapter.lzReceive(
            Origin(srcEid, peer, ++inboundNonce),
            bytes32(uint256(inboundNonce)),
            message,
            address(0),
            ""
        );
    }
}
