// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {UUPSProxy} from "src/lib/UUPSProxy.sol";
import {BeHYPEOFT} from "src/BeHYPEOFT.sol";
import {OFTControls} from "src/OFTControls.sol";
import {PausableUntil} from "src/lib/PausableUntil.sol";
import {PairwiseRateLimiter} from "src/lib/PairwiseRateLimiter.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {SendParam, MessagingFee} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {
    PausableUpgradeable
} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ControlsEndpointMock} from "test/mock/ControlsEndpointMock.sol";

/// @dev Unit tests for the incident-response controls on the L2 beHYPE OFT.
contract BeHYPEOFTControlsTest is Test {
    uint32 internal constant HYPE_EID = 30367;
    uint32 internal constant OTHER_EID = 30184;
    uint256 internal constant PAUSER_UNTIL = 3;
    uint256 internal constant BLACKLISTER = 4;
    uint256 internal constant WHITELISTER = 5;
    uint256 internal constant MESSAGE_OPERATOR = 6;
    uint256 internal constant EMERGENCY_GUARDIAN = 7;

    BeHYPEOFT internal oft;
    ControlsEndpointMock internal endpoint;

    address internal owner = makeAddr("owner");
    address internal pauser = makeAddr("pauser");
    address internal unpauser = makeAddr("unpauser");
    address internal guardian = makeAddr("guardian");
    address internal operator = makeAddr("operator");
    address internal lister = makeAddr("lister");
    address internal escrowAccount = makeAddr("escrow");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal stranger = makeAddr("stranger");
    bytes32 internal peer = bytes32(uint256(uint160(makeAddr("peer"))));
    uint64 internal inboundNonce;

    function setUp() public {
        // A chain-like clock: the timed-pause cooldown counts from timestamp zero for a first
        // pause.
        vm.warp(1_766_000_000);
        endpoint = new ControlsEndpointMock();
        BeHYPEOFT impl = new BeHYPEOFT(address(endpoint));
        oft = BeHYPEOFT(
            address(
                new UUPSProxy(
                    address(impl), abi.encodeCall(BeHYPEOFT.initialize, ("beHYPE", "beHYPE", owner))
                )
            )
        );
        vm.startPrank(owner);
        oft.setPeer(HYPE_EID, peer);
        oft.setPeer(OTHER_EID, peer);
        oft.setRole(pauser, oft.PROTOCOL_PAUSER(), true);
        oft.setRole(unpauser, oft.PROTOCOL_UNPAUSER(), true);
        oft.setRole(guardian, PAUSER_UNTIL, true);
        oft.setRole(guardian, EMERGENCY_GUARDIAN, true);
        oft.setRole(operator, MESSAGE_OPERATOR, true);
        oft.setRole(lister, BLACKLISTER, true);
        oft.setRole(lister, WHITELISTER, true);
        vm.stopPrank();
        _receive(HYPE_EID, alice, 100 ether);
        vm.deal(alice, 10 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // Defaults
    // ---------------------------------------------------------------------------------------------

    function test_Defaults_EveryControlOff() public view {
        assertEq(uint8(oft.allowlistMode()), uint8(IAllowlist.AllowlistMode.Open));
        assertEq(oft.escrow(), address(0));
        assertEq(oft.pausedUntil(), 0);
        assertEq(oft.pauseUntilDuration(), 0);
        assertFalse(oft.isLanePaused(HYPE_EID));
        assertEq(oft.rateLimits(HYPE_EID, false).window, 0);
        (, uint256 available) = oft.getAmountAvailable(HYPE_EID, true);
        assertEq(available, type(uint256).max);
        assertEq(oft.rateLimitFloor(HYPE_EID, true), 0);
    }

    function test_Defaults_SendAndReceiveWork() public {
        _send(alice, 10 ether, HYPE_EID);
        _receive(HYPE_EID, bob, 5 ether);
        assertEq(oft.balanceOf(alice), 90 ether);
        assertEq(oft.balanceOf(bob), 5 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F1 timed pause
    // ---------------------------------------------------------------------------------------------

    function test_PauseBridgeUntil_BlocksBothDirectionsUntilExpiry() public {
        _setDuration(8 hours);
        vm.prank(guardian);
        oft.pauseBridgeUntil();
        uint256 until = block.timestamp + 8 hours;
        assertEq(oft.pausedUntil(), until);

        vm.expectRevert(abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, until));
        _send(alice, 1 ether, HYPE_EID);
        vm.expectRevert(abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, until));
        _receive(HYPE_EID, bob, 1 ether);

        vm.warp(until + 1);
        _send(alice, 1 ether, HYPE_EID);
        _receive(HYPE_EID, bob, 1 ether);
        assertEq(oft.balanceOf(bob), 1 ether);
    }

    function test_PauseBridgeUntil_RevertsWithoutRole() public {
        _setDuration(8 hours);
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(pauser);
        oft.pauseBridgeUntil();
    }

    function test_PauseBridgeUntil_RevertsWhenDurationNotSet() public {
        vm.expectRevert(OFTControls.PauseUntilDurationNotSet.selector);
        vm.prank(guardian);
        oft.pauseBridgeUntil();
    }

    function test_PauseBridgeUntil_CooldownBlocksRepeatPause() public {
        _setDuration(8 hours);
        vm.prank(guardian);
        oft.pauseBridgeUntil();
        vm.warp(vm.getBlockTimestamp() + 8 hours + 1);
        vm.expectRevert(PausableUntil.PauserCooldownStillActive.selector);
        vm.prank(guardian);
        oft.pauseBridgeUntil();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(guardian);
        oft.pauseBridgeUntil();
    }

    function test_UnpauseBridgeUntil_OnlyUnpauserAndOnlyWhilePaused() public {
        vm.expectRevert(PausableUntil.ContractNotPausedUntil.selector);
        vm.prank(unpauser);
        oft.unpauseBridgeUntil();

        _setDuration(8 hours);
        vm.prank(guardian);
        oft.pauseBridgeUntil();
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(guardian);
        oft.unpauseBridgeUntil();

        vm.prank(unpauser);
        oft.unpauseBridgeUntil();
        assertEq(oft.pausedUntil(), 0);
        _send(alice, 1 ether, HYPE_EID);
    }

    function test_SetPauseUntilDuration_BoundsAndOwner() public {
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        vm.prank(guardian);
        oft.setPauseUntilDuration(8 hours);

        vm.startPrank(owner);
        vm.expectRevert(PausableUntil.InvalidPauseUntilDuration.selector);
        oft.setPauseUntilDuration(8 hours - 1);
        vm.expectRevert(PausableUntil.InvalidPauseUntilDuration.selector);
        oft.setPauseUntilDuration(3 days + 1);
        oft.setPauseUntilDuration(3 days);
        vm.stopPrank();
        assertEq(oft.pauseUntilDuration(), 3 days);
    }

    // ---------------------------------------------------------------------------------------------
    // F2 lane pause
    // ---------------------------------------------------------------------------------------------

    function test_LanePause_BlocksOnlyThatLane() public {
        vm.prank(pauser);
        oft.setLanePaused(HYPE_EID, true);
        assertTrue(oft.isLanePaused(HYPE_EID));

        vm.expectRevert(abi.encodeWithSelector(OFTControls.LanePaused.selector, HYPE_EID));
        _send(alice, 1 ether, HYPE_EID);
        vm.expectRevert(abi.encodeWithSelector(OFTControls.LanePaused.selector, HYPE_EID));
        _receive(HYPE_EID, bob, 1 ether);

        _send(alice, 1 ether, OTHER_EID);
        _receive(OTHER_EID, bob, 1 ether);

        vm.prank(unpauser);
        oft.setLanePaused(HYPE_EID, false);
        _send(alice, 1 ether, HYPE_EID);
    }

    function test_LanePause_PauseNeedsPauserAndUnpauseNeedsUnpauser() public {
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(unpauser);
        oft.setLanePaused(HYPE_EID, true);

        vm.prank(pauser);
        oft.setLanePaused(HYPE_EID, true);

        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(pauser);
        oft.setLanePaused(HYPE_EID, false);
    }

    function test_GlobalPause_StillBlocksBothDirections() public {
        vm.prank(pauser);
        oft.pauseBridge();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        _send(alice, 1 ether, HYPE_EID);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        _receive(HYPE_EID, bob, 1 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F3 allowlist, F4 escrow
    // ---------------------------------------------------------------------------------------------

    function test_SetAllowlistMode_NeedsEscrowAndOwner() public {
        vm.expectRevert(OFTControls.EscrowNotSet.selector);
        vm.prank(owner);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);

        vm.prank(owner);
        oft.setEscrow(escrowAccount);
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        vm.prank(lister);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);

        vm.prank(owner);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        assertEq(uint8(oft.allowlistMode()), uint8(IAllowlist.AllowlistMode.Blacklist));
    }

    function test_SetEscrow_CannotClearWhileEnforcedAndOnlyOwner() public {
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        vm.prank(guardian);
        oft.setEscrow(escrowAccount);

        _armBlacklist();
        vm.expectRevert(OFTControls.EscrowNotSet.selector);
        vm.prank(owner);
        oft.setEscrow(address(0));
    }

    function test_SetBlacklisted_NeedsBlacklister() public {
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(guardian);
        oft.setBlacklisted(_params(bob, true));
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(guardian);
        oft.setWhitelisted(_params(bob, true));
    }

    function test_Blacklist_BlocksSendAndTransfers() public {
        _armBlacklist();
        vm.prank(lister);
        oft.setBlacklisted(_params(alice, true));

        vm.expectRevert(
            abi.encodeWithSelector(
                IAllowlist.NotAllowlisted.selector, alice, IAllowlist.AllowlistMode.Blacklist
            )
        );
        _send(alice, 1 ether, HYPE_EID);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAllowlist.NotAllowlisted.selector, alice, IAllowlist.AllowlistMode.Blacklist
            )
        );
        vm.prank(alice);
        oft.transfer(bob, 1 ether);

        _receive(HYPE_EID, bob, 1 ether);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAllowlist.NotAllowlisted.selector, alice, IAllowlist.AllowlistMode.Blacklist
            )
        );
        vm.prank(bob);
        oft.transfer(alice, 1 ether);
    }

    function test_Blacklist_CreditToBlockedRecipientGoesToEscrow() public {
        _armBlacklist();
        vm.prank(lister);
        oft.setBlacklisted(_params(bob, true));

        vm.expectEmit(address(oft));
        emit OFTControls.CreditRedirected(bob, escrowAccount, 2 ether);
        _receive(HYPE_EID, bob, 2 ether);
        assertEq(oft.balanceOf(bob), 0);
        assertEq(oft.balanceOf(escrowAccount), 2 ether);
    }

    function test_Whitelist_OnlyListedAccountsMove() public {
        vm.startPrank(owner);
        oft.setEscrow(escrowAccount);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Whitelist);
        vm.stopPrank();

        vm.expectRevert(
            abi.encodeWithSelector(
                IAllowlist.NotAllowlisted.selector, alice, IAllowlist.AllowlistMode.Whitelist
            )
        );
        _send(alice, 1 ether, HYPE_EID);

        vm.prank(lister);
        oft.setWhitelisted(_params(alice, true));
        _send(alice, 1 ether, HYPE_EID);

        _receive(HYPE_EID, bob, 1 ether);
        assertEq(oft.balanceOf(escrowAccount), 1 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F5 recover funds
    // ---------------------------------------------------------------------------------------------

    function test_RecoverFunds_MovesBlacklistedBalance() public {
        _armBlacklist();
        vm.prank(lister);
        oft.setBlacklisted(_params(alice, true));

        vm.expectEmit(address(oft));
        emit BeHYPEOFT.FundsRecovered(alice, escrowAccount, 40 ether);
        vm.prank(owner);
        oft.recoverFunds(alice, escrowAccount, 40 ether);
        assertEq(oft.balanceOf(alice), 60 ether);
        assertEq(oft.balanceOf(escrowAccount), 40 ether);
    }

    function test_RecoverFunds_Reverts() public {
        vm.expectRevert(abi.encodeWithSelector(BeHYPEOFT.CannotRecoverFrom.selector, alice));
        vm.prank(owner);
        oft.recoverFunds(alice, escrowAccount, 1 ether);

        _armBlacklist();
        vm.expectRevert(abi.encodeWithSelector(BeHYPEOFT.CannotRecoverFrom.selector, alice));
        vm.prank(owner);
        oft.recoverFunds(alice, escrowAccount, 1 ether);

        vm.prank(lister);
        oft.setBlacklisted(_params(alice, true));
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        vm.prank(lister);
        oft.recoverFunds(alice, escrowAccount, 1 ether);

        vm.expectRevert();
        vm.prank(owner);
        oft.recoverFunds(alice, address(0), 1 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F7 lane rate limits, F9 guardian floor
    // ---------------------------------------------------------------------------------------------

    function test_OutboundRateLimit_BlocksAboveLimitAndDecays() public {
        vm.prank(owner);
        oft.setRateLimit(HYPE_EID, false, 10 ether, 1 hours);

        _send(alice, 10 ether, HYPE_EID);
        vm.expectRevert(PairwiseRateLimiter.OutboundRateLimitExceeded.selector);
        _send(alice, 1 ether, HYPE_EID);

        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        (uint256 inFlight, uint256 available) = oft.getAmountAvailable(HYPE_EID, false);
        assertEq(inFlight, 5 ether);
        assertEq(available, 5 ether);
        _send(alice, 5 ether, HYPE_EID);

        _send(alice, 1 ether, OTHER_EID);
    }

    function test_InboundRateLimit_BlocksAboveLimit() public {
        vm.prank(owner);
        oft.setRateLimit(HYPE_EID, true, 3 ether, 1 hours);
        _receive(HYPE_EID, bob, 3 ether);
        vm.expectRevert(PairwiseRateLimiter.InboundRateLimitExceeded.selector);
        _receive(HYPE_EID, bob, 1 ether);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _receive(HYPE_EID, bob, 3 ether);
    }

    function test_SetRateLimit_RejectsLimitWithoutWindowAndNonOwner() public {
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        vm.prank(guardian);
        oft.setRateLimit(HYPE_EID, false, 10 ether, 1 hours);

        vm.expectRevert(PairwiseRateLimiter.InvalidRateLimit.selector);
        vm.prank(owner);
        oft.setRateLimit(HYPE_EID, false, 10 ether, 0);
    }

    function test_SetRateLimit_ZeroWindowRemovesLimit() public {
        vm.startPrank(owner);
        oft.setRateLimit(HYPE_EID, false, 1 ether, 1 hours);
        oft.setRateLimit(HYPE_EID, false, 0, 0);
        vm.stopPrank();
        _send(alice, 50 ether, HYPE_EID);
    }

    function test_LowerRateLimit_GuardianLowersToFloor() public {
        vm.startPrank(owner);
        oft.setRateLimit(HYPE_EID, true, 100 ether, 1 hours);
        oft.setRateLimitFloor(HYPE_EID, true, 10 ether);
        vm.stopPrank();

        vm.prank(guardian);
        oft.lowerRateLimit(HYPE_EID, true, 10 ether);
        assertEq(oft.rateLimits(HYPE_EID, true).limit, 10 ether);
        assertEq(oft.rateLimits(HYPE_EID, true).window, 1 hours);
    }

    function test_LowerRateLimit_Reverts() public {
        vm.expectRevert(PairwiseRateLimiter.InvalidRateLimit.selector);
        vm.prank(guardian);
        oft.lowerRateLimit(HYPE_EID, true, 1 ether);

        vm.startPrank(owner);
        oft.setRateLimit(HYPE_EID, true, 100 ether, 1 hours);
        vm.stopPrank();
        vm.expectRevert(PairwiseRateLimiter.InvalidRateLimit.selector);
        vm.prank(guardian);
        oft.lowerRateLimit(HYPE_EID, true, 50 ether);

        vm.prank(owner);
        oft.setRateLimitFloor(HYPE_EID, true, 10 ether);
        vm.startPrank(guardian);
        vm.expectRevert(PairwiseRateLimiter.InvalidRateLimit.selector);
        oft.lowerRateLimit(HYPE_EID, true, 9 ether);
        vm.expectRevert(PairwiseRateLimiter.InvalidRateLimit.selector);
        oft.lowerRateLimit(HYPE_EID, true, 0);
        vm.expectRevert(PairwiseRateLimiter.InvalidRateLimit.selector);
        oft.lowerRateLimit(HYPE_EID, true, 100 ether);
        vm.expectRevert(PairwiseRateLimiter.InvalidRateLimit.selector);
        oft.lowerRateLimit(HYPE_EID, true, 200 ether);
        vm.stopPrank();

        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(pauser);
        oft.lowerRateLimit(HYPE_EID, true, 50 ether);
    }

    function test_SetRateLimitFloor_Reverts() public {
        vm.expectRevert(PairwiseRateLimiter.InvalidRateLimit.selector);
        vm.prank(owner);
        oft.setRateLimitFloor(HYPE_EID, false, 1 ether);

        vm.prank(owner);
        oft.setRateLimit(HYPE_EID, false, 10 ether, 1 hours);
        vm.expectRevert(PairwiseRateLimiter.InvalidRateLimit.selector);
        vm.prank(owner);
        oft.setRateLimitFloor(HYPE_EID, false, 11 ether);

        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        vm.prank(guardian);
        oft.setRateLimitFloor(HYPE_EID, false, 1 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F8 message operations
    // ---------------------------------------------------------------------------------------------

    function test_MessageOperations_ForwardToEndpoint() public {
        Origin memory origin = Origin(HYPE_EID, peer, 7);
        vm.startPrank(operator);
        oft.skip(origin);
        _assertLastCall(endpoint.skip.selector, 7, bytes32(0));
        oft.nilify(origin, keccak256("payload"));
        _assertLastCall(endpoint.nilify.selector, 7, keccak256("payload"));
        oft.burn(origin, keccak256("payload"));
        _assertLastCall(endpoint.burn.selector, 7, keccak256("payload"));
        oft.clear(origin, bytes32(uint256(1)), hex"beef");
        _assertLastCall(
            endpoint.clear.selector, 7, keccak256(abi.encodePacked(bytes32(uint256(1)), hex"beef"))
        );
        vm.stopPrank();
    }

    function test_MessageOperations_RevertWithoutRole() public {
        Origin memory origin = Origin(HYPE_EID, peer, 7);
        vm.startPrank(guardian);
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        oft.skip(origin);
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        oft.clear(origin, bytes32(0), "");
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        oft.nilify(origin, bytes32(0));
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        oft.burn(origin, bytes32(0));
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------
    // F11 pauser revoke
    // ---------------------------------------------------------------------------------------------

    function test_RevokePauser_UnpauserRemovesBothPauseRoles() public {
        vm.startPrank(unpauser);
        oft.revokePauser(pauser, false);
        oft.revokePauser(guardian, true);
        vm.stopPrank();
        assertFalse(oft.hasRole(pauser, oft.PROTOCOL_PAUSER()));
        assertFalse(oft.hasRole(guardian, PAUSER_UNTIL));
        assertTrue(oft.hasRole(guardian, EMERGENCY_GUARDIAN));

        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(pauser);
        oft.pauseBridge();
        _setDuration(8 hours);
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(guardian);
        oft.pauseBridgeUntil();
    }

    function test_RevokePauser_RevertsForNonUnpauser() public {
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(pauser);
        oft.revokePauser(pauser, false);
    }

    // ---------------------------------------------------------------------------------------------
    // F13 pathway block
    // ---------------------------------------------------------------------------------------------

    function test_BlockPathway_PointsBothDirectionsAtBlockedLibrary() public {
        address blocked = endpoint.blockedLibrary();
        vm.startPrank(guardian);
        oft.blockPathway(HYPE_EID, false);
        oft.blockPathway(HYPE_EID, true);
        vm.stopPrank();
        assertEq(endpoint.getSendLibrary(address(oft), HYPE_EID), blocked);
        (address lib, bool isDefault) = endpoint.getReceiveLibrary(address(oft), HYPE_EID);
        assertEq(lib, blocked);
        assertFalse(isDefault);
        (, uint256 expiry) = endpoint.receiveLibraryTimeout(address(oft), HYPE_EID);
        assertEq(expiry, 0);
        assertEq(endpoint.getSendLibrary(address(oft), OTHER_EID), endpoint.DEFAULT_SEND_LIB());
    }

    function test_BlockPathway_RepeatCallDoesNotRevert() public {
        vm.startPrank(guardian);
        oft.blockPathway(HYPE_EID, false);
        oft.blockPathway(HYPE_EID, false);
        oft.blockPathway(HYPE_EID, true);
        oft.blockPathway(HYPE_EID, true);
        vm.stopPrank();
    }

    function test_BlockPathway_EndsGracePeriodOfPreviousLibrary() public {
        address blocked = endpoint.blockedLibrary();
        vm.startPrank(address(oft));
        endpoint.setReceiveLibrary(address(oft), HYPE_EID, address(0x1111), 0);
        endpoint.setReceiveLibrary(address(oft), HYPE_EID, blocked, 1000);
        vm.stopPrank();
        (, uint256 expiry) = endpoint.receiveLibraryTimeout(address(oft), HYPE_EID);
        assertGt(expiry, block.number);

        vm.prank(guardian);
        oft.blockPathway(HYPE_EID, true);
        (address previous, uint256 cleared) =
            endpoint.receiveLibraryTimeout(address(oft), HYPE_EID);
        assertEq(previous, address(0));
        assertEq(cleared, 0);
    }

    function test_BlockPathway_RevertsWithoutRole() public {
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(operator);
        oft.blockPathway(HYPE_EID, true);
    }

    // ---------------------------------------------------------------------------------------------
    // F6 roles and storage
    // ---------------------------------------------------------------------------------------------

    function test_RoleIds_MatchControlRoleOrder() public {
        address holder = makeAddr("holder");
        vm.prank(owner);
        oft.setRole(holder, 6, true);
        vm.prank(holder);
        oft.skip(Origin(HYPE_EID, peer, 1));

        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(holder);
        oft.blockPathway(HYPE_EID, true);
    }

    function test_Storage_NoSequentialSlotsUsed() public view {
        for (uint256 slot = 0; slot < 8; ++slot) {
            assertEq(vm.load(address(oft), bytes32(slot)), bytes32(0));
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _setDuration(uint256 duration) internal {
        vm.prank(owner);
        oft.setPauseUntilDuration(duration);
    }

    function _armBlacklist() internal {
        vm.startPrank(owner);
        oft.setEscrow(escrowAccount);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
    }

    function _params(address user, bool enabled)
        internal
        pure
        returns (IAllowlist.SetAllowlistParam[] memory p)
    {
        p = new IAllowlist.SetAllowlistParam[](1);
        p[0] = IAllowlist.SetAllowlistParam(user, enabled);
    }

    function _send(address from, uint256 amount, uint32 dstEid) internal {
        SendParam memory param =
            SendParam(dstEid, bytes32(uint256(uint160(from))), amount, amount, "", "", "");
        vm.prank(from);
        oft.send{value: 0.01 ether}(param, MessagingFee(0.01 ether, 0), from);
    }

    function _receive(uint32 srcEid, address to, uint256 amount) internal {
        bytes memory message =
            abi.encodePacked(bytes32(uint256(uint160(to))), uint64(amount / 1e12));
        vm.prank(address(endpoint));
        oft.lzReceive(
            Origin(srcEid, peer, ++inboundNonce),
            bytes32(uint256(inboundNonce)),
            message,
            address(0),
            ""
        );
    }

    function _assertLastCall(bytes4 selector, uint64 nonce, bytes32 data) internal view {
        (bytes4 sel, address app, uint32 srcEid, bytes32 sender, uint64 n, bytes32 d) =
            endpoint.lastCall();
        assertEq(sel, selector);
        assertEq(app, address(oft));
        assertEq(srcEid, HYPE_EID);
        assertEq(sender, peer);
        assertEq(n, nonce);
        assertEq(d, data);
    }
}
