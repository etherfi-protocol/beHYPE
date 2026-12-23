// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseTest, BeHYPE, BeHYPEOFTAdapter, IRoleRegistry} from "test/Base.t.sol";

/// @dev The native beHYPE mint stops while the OFT adapter's global bridge pause is on.
contract BeHYPEMintGateTest is BaseTest {
    uint32 internal constant OP_EID = 30111;

    BeHYPEOFTAdapter internal adapter;

    function setUp() public override {
        super.setUp();
        adapter = beHYPEOFTAdapter;
    }

    function test_NativeMint_StopsDuringBridgePause() public {
        vm.prank(admin);
        beHYPE.setOFTAdapter(address(adapter));
        assertEq(beHYPE.oftAdapter(), address(adapter));

        vm.prank(pauser);
        adapter.pauseBridge();
        vm.expectRevert(BeHYPE.BridgePaused.selector);
        _mintTokens(user2, 1 ether);

        vm.prank(guardian);
        adapter.unpauseBridge();
        _mintTokens(user2, 1 ether);
        assertEq(beHYPE.balanceOf(user2), 1 ether);
    }

    function test_NativeMint_LanePauseDoesNotStopMint() public {
        vm.prank(admin);
        beHYPE.setOFTAdapter(address(adapter));
        vm.prank(pauser);
        adapter.setLanePaused(OP_EID, true);
        _mintTokens(user2, 1 ether);
        assertEq(beHYPE.balanceOf(user2), 1 ether);
    }

    function test_NativeMint_NoAdapterSetMeansNoCheck() public {
        vm.prank(pauser);
        adapter.pauseBridge();
        _mintTokens(user2, 1 ether);
        assertEq(beHYPE.balanceOf(user2), 1 ether);
    }

    function test_SetOFTAdapter_OnlyUpgrader() public {
        vm.expectRevert(IRoleRegistry.OnlyProtocolUpgrader.selector);
        vm.prank(guardian);
        beHYPE.setOFTAdapter(address(adapter));
    }
}
