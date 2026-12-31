// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {UUPSProxy} from "src/lib/UUPSProxy.sol";
import {BeHYPEOFT} from "src/BeHYPEOFT.sol";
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
import {
    PausableUpgradeable
} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ControlsEndpointMock} from "test/mock/ControlsEndpointMock.sol";

/// @dev Unit tests for the controls on the L2 beHYPE OFT: the LayerZero 4.0.27 modules behind the
/// Solady roles, the shared LanePause and the endpoint pass-throughs.
contract BeHYPEOFTControlsTest is Test {
    uint32 internal constant HYPE_EID = 30367;
    uint32 internal constant OTHER_EID = 30184;
    uint256 internal constant BLACKLISTER = 3;
    uint256 internal constant WHITELISTER = 4;
    uint256 internal constant MESSAGE_OPERATOR = 5;

    BeHYPEOFT internal oft;
    ControlsEndpointMock internal endpoint;

    address internal owner = makeAddr("owner");
    address internal pauser = makeAddr("pauser");
    address internal unpauser = makeAddr("unpauser");
    address internal operator = makeAddr("operator");
    address internal lister = makeAddr("lister");
    address internal escrowAccount = makeAddr("escrow");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    bytes32 internal peer = bytes32(uint256(uint160(makeAddr("peer"))));
    uint64 internal inboundNonce;

    function setUp() public {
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
        oft.setRole(operator, MESSAGE_OPERATOR, true);
        oft.setRole(lister, BLACKLISTER, true);
        oft.setRole(lister, WHITELISTER, true);
        oft.setRateLimitConfigs(_limits(HYPE_EID, 1_000 ether, 1_000 ether));
        oft.setRateLimitConfigs(_limits(OTHER_EID, 1_000 ether, 1_000 ether));
        vm.stopPrank();
        _receive(HYPE_EID, alice, 100 ether);
        vm.deal(alice, 10 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // Defaults
    // ---------------------------------------------------------------------------------------------

    function test_Defaults_ControlsOff() public view {
        assertEq(uint8(oft.allowlistMode()), uint8(IAllowlist.AllowlistMode.Open));
        assertEq(oft.creditRedirectConfig().escrow, address(0));
        assertFalse(oft.isLanePaused(HYPE_EID));
        assertFalse(oft.paused());
    }

    function test_Defaults_SendAndReceiveWork() public {
        _send(alice, 10 ether, HYPE_EID);
        _receive(HYPE_EID, bob, 5 ether);
        assertEq(oft.balanceOf(alice), 90 ether);
        assertEq(oft.balanceOf(bob), 5 ether);
    }

    /// @dev LayerZero closes an id with no active config in both directions.
    function test_RateLimit_UnconfiguredLaneIsClosed() public {
        uint32 eid = 30101;
        vm.prank(owner);
        oft.setPeer(eid, peer);
        vm.expectRevert(_exceeded(0, 1 ether));
        _send(alice, 1 ether, eid);
        vm.expectRevert(_exceeded(0, 1 ether));
        _receive(eid, bob, 1 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // Global pause and F2 lane pause
    // ---------------------------------------------------------------------------------------------

    function test_GlobalPause_BlocksBothDirections() public {
        vm.prank(pauser);
        oft.pauseBridge();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        _send(alice, 1 ether, HYPE_EID);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        _receive(HYPE_EID, bob, 1 ether);
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(pauser);
        oft.unpauseBridge();
        vm.prank(unpauser);
        oft.unpauseBridge();
        _send(alice, 1 ether, HYPE_EID);
    }

    function test_LanePause_BlocksOnlyThatLane() public {
        vm.prank(pauser);
        oft.setLanePaused(HYPE_EID, true);
        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, HYPE_EID));
        _send(alice, 1 ether, HYPE_EID);
        vm.expectRevert(abi.encodeWithSelector(LanePause.LanePaused.selector, HYPE_EID));
        _receive(HYPE_EID, bob, 1 ether);
        _send(alice, 1 ether, OTHER_EID);
        _receive(OTHER_EID, bob, 1 ether);

        vm.prank(unpauser);
        oft.setLanePaused(HYPE_EID, false);
        _send(alice, 1 ether, HYPE_EID);
    }

    function test_LanePause_Roles() public {
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(unpauser);
        oft.setLanePaused(HYPE_EID, true);
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(pauser);
        oft.setLanePaused(HYPE_EID, false);
    }

    /// @dev A repeat is a no-op with no event, and the role check still runs first.
    function test_LanePause_RepeatIsNoOp() public {
        vm.prank(pauser);
        oft.setLanePaused(HYPE_EID, true);
        vm.recordLogs();
        vm.prank(pauser);
        oft.setLanePaused(HYPE_EID, true);
        assertTrue(oft.isLanePaused(HYPE_EID));
        vm.prank(unpauser);
        oft.setLanePaused(OTHER_EID, false);
        assertFalse(oft.isLanePaused(OTHER_EID));
        assertEq(vm.getRecordedLogs().length, 0);

        vm.startPrank(alice);
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        oft.setLanePaused(HYPE_EID, true);
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        oft.setLanePaused(OTHER_EID, false);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------
    // F3 allowlist and F4 credit redirect
    // ---------------------------------------------------------------------------------------------

    function test_Allowlist_AdminAndRoles() public {
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        vm.prank(lister);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(pauser);
        oft.setBlacklisted(_params(bob));
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        vm.prank(pauser);
        oft.setWhitelisted(_params(bob));
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        vm.prank(lister);
        oft.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(oft), escrowAccount)
        );
    }

    function test_Blacklist_BlocksSendAndTransfers() public {
        _armBlacklist();
        vm.prank(lister);
        oft.setBlacklisted(_params(alice));
        bytes memory blocked = abi.encodeWithSelector(
            IAllowlist.NotAllowlisted.selector, alice, IAllowlist.AllowlistMode.Blacklist
        );
        vm.expectRevert(blocked);
        _send(alice, 1 ether, HYPE_EID);
        vm.expectRevert(blocked);
        vm.prank(alice);
        oft.transfer(bob, 1 ether);

        _receive(HYPE_EID, bob, 1 ether);
        vm.expectRevert(blocked);
        vm.prank(bob);
        oft.transfer(alice, 1 ether);
    }

    function test_CreditRedirect_BlockedRecipientPaysEscrow() public {
        _armBlacklist();
        vm.prank(lister);
        oft.setBlacklisted(_params(bob));
        vm.expectEmit(address(oft));
        emit ICreditRedirect.CreditRedirected(bob, escrowAccount, 2 ether);
        _receive(HYPE_EID, bob, 2 ether);
        assertEq(oft.balanceOf(bob), 0);
        assertEq(oft.balanceOf(escrowAccount), 2 ether);
    }

    function test_CreditRedirect_RejectsHalfConfig() public {
        vm.expectRevert(ICreditRedirect.InvalidCreditRedirectConfig.selector);
        vm.prank(owner);
        oft.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(address(oft), address(0)));
    }

    function test_CreditRedirect_RejectsOwnAddress() public {
        vm.expectRevert(OFTControls.InvalidEscrow.selector);
        vm.prank(owner);
        oft.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(oft), address(oft))
        );
    }

    function test_AllowlistMode_NeedsEscrow() public {
        vm.startPrank(owner);
        vm.expectRevert(OFTControls.CreditRedirectNotSet.selector);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.expectRevert(OFTControls.CreditRedirectNotSet.selector);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Whitelist);
        vm.stopPrank();

        _armBlacklist();
        ICreditRedirect.CreditRedirectConfig memory none;
        vm.startPrank(owner);
        vm.expectRevert(OFTControls.CreditRedirectNotSet.selector);
        oft.setCreditRedirectConfig(none);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Open);
        oft.setCreditRedirectConfig(none);
        vm.stopPrank();
        assertEq(oft.creditRedirectConfig().escrow, address(0));
    }

    function test_CreditRedirect_UsesOwnAllowlist() public {
        vm.startPrank(owner);
        oft.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(0xdead), escrowAccount)
        );
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
        vm.prank(lister);
        oft.setBlacklisted(_params(bob));
        _receive(HYPE_EID, bob, 2 ether);
        assertEq(oft.balanceOf(escrowAccount), 2 ether);
    }

    function test_Whitelist_OnlyListedAccountsMove() public {
        vm.startPrank(owner);
        oft.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(oft), escrowAccount)
        );
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Whitelist);
        vm.stopPrank();
        vm.expectRevert(
            abi.encodeWithSelector(
                IAllowlist.NotAllowlisted.selector, alice, IAllowlist.AllowlistMode.Whitelist
            )
        );
        _send(alice, 1 ether, HYPE_EID);
        vm.prank(lister);
        oft.setWhitelisted(_params(alice));
        _send(alice, 1 ether, HYPE_EID);
        _receive(HYPE_EID, bob, 1 ether);
        assertEq(oft.balanceOf(escrowAccount), 1 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F7 lane rate limits
    // ---------------------------------------------------------------------------------------------

    function test_RateLimit_OutboundBlocksAndDecays() public {
        vm.prank(owner);
        oft.setRateLimitConfigs(_limits(HYPE_EID, 10 ether, 10 ether));
        _send(alice, 10 ether, HYPE_EID);
        vm.expectRevert(_exceeded(0, 1 ether));
        _send(alice, 1 ether, HYPE_EID);
        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        (uint256 used, uint256 available,,) = oft.getRateLimitUsages(HYPE_EID);
        assertEq(used, 5 ether);
        assertEq(available, 5 ether);
        _send(alice, 5 ether, HYPE_EID);
        _send(alice, 1 ether, OTHER_EID);
    }

    function test_RateLimit_InboundBlocks() public {
        vm.prank(owner);
        oft.setRateLimitConfigs(_limits(OTHER_EID, 10 ether, 3 ether));
        _receive(OTHER_EID, bob, 3 ether);
        vm.expectRevert(_exceeded(0, 1 ether));
        _receive(OTHER_EID, bob, 1 ether);
    }

    /// @dev 12 hours into a 24 hour window half of the usage has decayed. Lowering the limit keeps
    /// that decay instead of recomputing it at the new rate.
    function test_RateLimit_ConfigChangeKeepsPastDecay() public {
        IRateLimiter.SetRateLimitConfigParam[] memory p = _limits(HYPE_EID, 100 ether, 100 ether);
        p[0].config.outboundWindow = 1 days;
        p[0].config.inboundWindow = 1 days;
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(owner);
        oft.setRateLimitConfigs(p);
        _send(alice, 100 ether, HYPE_EID);
        _receive(HYPE_EID, alice, 100 ether);
        vm.warp(vm.getBlockTimestamp() + 12 hours);

        p[0].config.outboundLimit = 10 ether;
        p[0].config.inboundLimit = 10 ether;
        vm.prank(owner);
        oft.setRateLimitConfigs(p);
        (uint256 outUsed,, uint256 inUsed,) = oft.getRateLimitUsages(HYPE_EID);
        assertEq(outUsed, 50 ether);
        assertEq(inUsed, 50 ether);
    }

    function test_RateLimit_GlobalStateRejected() public {
        vm.expectRevert(OFTControls.GlobalStateNotSupported.selector);
        vm.prank(owner);
        oft.setRateLimitGlobalConfig(IRateLimiter.RateLimitGlobalConfig(true, false));
    }

    function test_RateLimit_SettersOnlyOwner() public {
        vm.startPrank(lister);
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        oft.setRateLimitConfigs(_limits(HYPE_EID, 1, 1));
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        oft.setRateLimitGlobalConfig(IRateLimiter.RateLimitGlobalConfig(false, true));
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        oft.setRateLimitStates(new IRateLimiter.SetRateLimitStateParam[](0));
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        oft.setRateLimitAddressExemptions(new IRateLimiter.SetRateLimitAddressExemptionParam[](0));
        vm.expectRevert(BeHYPEOFT.OnlyOwner.selector);
        oft.checkpointRateLimits(new uint256[](0));
        vm.stopPrank();
    }

    function test_RateLimit_GlobalDisableOpensClosedLane() public {
        uint32 eid = 30101;
        vm.startPrank(owner);
        oft.setPeer(eid, peer);
        oft.setRateLimitGlobalConfig(IRateLimiter.RateLimitGlobalConfig(false, true));
        vm.stopPrank();
        _send(alice, 1 ether, eid);
    }

    // ---------------------------------------------------------------------------------------------
    // F8 endpoint pass-throughs
    // ---------------------------------------------------------------------------------------------

    function test_MessageOperations_ForwardToEndpoint() public {
        Origin memory origin = Origin(HYPE_EID, peer, 7);
        bytes32 payloadHash = keccak256("payload");
        vm.startPrank(operator);
        oft.nilify(origin, payloadHash);
        _assertLastCall(endpoint.nilify.selector, payloadHash);
        oft.burn(origin, payloadHash);
        _assertLastCall(endpoint.burn.selector, payloadHash);
        oft.clear(origin, bytes32(uint256(1)), hex"beef");
        _assertLastCall(
            endpoint.clear.selector, keccak256(abi.encodePacked(bytes32(uint256(1)), hex"beef"))
        );
        vm.stopPrank();
    }

    function test_MessageOperations_RevertWithoutRole() public {
        Origin memory origin = Origin(HYPE_EID, peer, 7);
        vm.startPrank(lister);
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        oft.clear(origin, bytes32(0), "");
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        oft.nilify(origin, bytes32(0));
        vm.expectRevert(BeHYPEOFT.NotAuthorized.selector);
        oft.burn(origin, bytes32(0));
        vm.stopPrank();
    }

    function test_MessageOperations_HaveNoSkip() public {
        vm.prank(operator);
        (bool ok,) = address(oft)
            .call(abi.encodeWithSignature("skip((uint32,bytes32,uint64))", HYPE_EID, peer, 7));
        assertFalse(ok);
    }

    // ---------------------------------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------------------------------

    function test_Storage_NoSequentialSlotsUsed() public view {
        for (uint256 slot = 0; slot < 8; ++slot) {
            assertEq(vm.load(address(oft), bytes32(slot)), bytes32(0));
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _limits(uint32 eid, uint96 outbound, uint96 inbound)
        internal
        pure
        returns (IRateLimiter.SetRateLimitConfigParam[] memory p)
    {
        p = new IRateLimiter.SetRateLimitConfigParam[](1);
        p[0] = IRateLimiter.SetRateLimitConfigParam(
            eid,
            IRateLimiter.RateLimitConfig(
                true, true, true, false, false, outbound, inbound, 1 hours, 1 hours
            )
        );
    }

    function _armBlacklist() internal {
        vm.startPrank(owner);
        oft.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(oft), escrowAccount)
        );
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
    }

    function _params(address user) internal pure returns (IAllowlist.SetAllowlistParam[] memory p) {
        p = new IAllowlist.SetAllowlistParam[](1);
        p[0] = IAllowlist.SetAllowlistParam(user, true);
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
        ++inboundNonce;
        vm.prank(address(endpoint));
        oft.lzReceive(
            Origin(srcEid, peer, inboundNonce),
            bytes32(uint256(inboundNonce)),
            message,
            address(0),
            ""
        );
    }

    function _assertLastCall(bytes4 selector, bytes32 data) internal view {
        (bytes4 sel, address app, uint32 srcEid, bytes32 sender, uint64 n, bytes32 d) =
            endpoint.lastCall();
        assertEq(sel, selector);
        assertEq(app, address(oft));
        assertEq(srcEid, HYPE_EID);
        assertEq(sender, peer);
        assertEq(n, 7);
        assertEq(d, data);
    }

    function _exceeded(uint256 available, uint256 requested) internal pure returns (bytes memory) {
        bytes4 selector = IRateLimiter.RateLimitExceeded.selector;
        return abi.encodeWithSelector(selector, available, requested);
    }
}
