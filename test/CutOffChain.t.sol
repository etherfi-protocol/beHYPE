// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseTest, BeHYPEOFT, BeHYPEOFTAdapter, UUPSProxy} from "test/Base.t.sol";
import {CutOffChain} from "script/oft-controls/CutOffChain.s.sol";
import {OFTControls} from "src/OFTControls.sol";
import {LibraryEndpointMock} from "test/mock/LibraryEndpointMock.sol";

contract CutOffChainHarness is CutOffChain {
    string private _rootDir;

    constructor(string memory rootDir) {
        _rootDir = rootDir;
    }

    function _root() internal view override returns (string memory) {
        return _rootDir;
    }
}

contract SafeStub {
    function getThreshold() external pure returns (uint256) {
        return 3;
    }
}

/// @dev An OFT from before the upgrade: the whole-bridge pause and no isLanePaused.
contract OldOFTStub {
    address public endpoint;
    address private _pauser;
    bool public paused;

    constructor(address endpoint_, address pauser_) {
        endpoint = endpoint_;
        _pauser = pauser_;
    }

    function peers(uint32) external pure returns (bytes32) {
        return bytes32(uint256(1));
    }

    function roleHolders(uint256) external view returns (address[] memory holders) {
        holders = new address[](1);
        holders[0] = _pauser;
    }

    function pauseBridge() external {
        require(msg.sender == _pauser);
        paused = true;
    }
}

/// @dev Offline tests for CutOffChain against an endpoint mock with per-lane libraries.
contract CutOffChainTest is BaseTest {
    uint32 internal constant EID = 30367;
    uint32 internal constant OTHER_EID = 30111;

    LibraryEndpointMock internal endpoint;
    BeHYPEOFT internal oft;
    address internal owner = makeAddr("owner");
    address internal safe;
    address internal blocked;

    function setUp() public override {
        super.setUp();
        endpoint = new LibraryEndpointMock();
        blocked = endpoint.blockedLibrary();
        safe = address(new SafeStub());
        bytes memory init = abi.encodeCall(BeHYPEOFT.initialize, ("beHYPE", "beHYPE", owner));
        oft = BeHYPEOFT(address(new UUPSProxy(address(new BeHYPEOFT(address(endpoint))), init)));
        endpoint.setMockDelegate(address(oft), safe);
        vm.startPrank(owner);
        oft.setPeer(EID, bytes32(uint256(1)));
        oft.setPeer(OTHER_EID, bytes32(uint256(1)));
        oft.setRole(pauser, 1, true);
        oft.setRole(safe, 1, true);
        vm.stopPrank();
        vm.deal(pauser, 1 ether);
    }

    function test_CutOff_WritesPauseAndLibraryFiles() public {
        string memory dir = _run("full", address(oft), EID);
        bytes memory pause = abi.encodeCall(OFTControls.setLanePaused, (EID, true));
        string memory raw = vm.readFile(string.concat(dir, "1-pause-lane-tx.json"));
        assertEq(vm.parseJsonAddress(raw, ".to"), address(oft));
        assertEq(vm.parseJsonBytes(raw, ".data"), pause);
        string memory file = string.concat("1-pause-lane-safe-", vm.toString(safe), ".json");
        string memory bundle = vm.readFile(string.concat(dir, file));
        assertEq(vm.parseJsonAddress(bundle, ".safeAddress"), safe);
        assertEq(vm.parseJsonBytes(bundle, ".transactions[0].data"), pause);
        assertTrue(oft.isLanePaused(EID));
        assertFalse(oft.isLanePaused(OTHER_EID));

        string memory libs = vm.readFile(string.concat(dir, "2-block-libraries.json"));
        assertEq(vm.parseJsonAddress(libs, ".safeAddress"), safe);
        assertEq(
            vm.parseJsonBytes(libs, ".transactions[0].data"),
            abi.encodeCall(endpoint.setSendLibrary, (address(oft), EID, blocked))
        );
        assertEq(
            vm.parseJsonBytes(libs, ".transactions[1].data"),
            abi.encodeCall(endpoint.setReceiveLibrary, (address(oft), EID, blocked, 0))
        );
        assertEq(endpoint.sendLibrary(address(oft), EID), blocked);
        assertEq(endpoint.receiveLibrary(address(oft), EID), blocked);
        assertEq(endpoint.sendLibrary(address(oft), OTHER_EID), address(0));
    }

    function test_CutOff_SendsOnlyWhatIsLeft() public {
        vm.prank(pauser);
        oft.setLanePaused(EID, true);
        vm.prank(safe);
        endpoint.setSendLibrary(address(oft), EID, blocked);
        string memory dir = _run("partial", address(oft), EID);
        assertFalse(vm.exists(string.concat(dir, "1-pause-lane-tx.json")));
        string memory libs = vm.readFile(string.concat(dir, "2-block-libraries.json"));
        assertFalse(vm.keyExistsJson(libs, ".transactions[1]"));
        assertEq(endpoint.receiveLibrary(address(oft), EID), blocked);

        // The lane is now fully cut off, so another run writes nothing and drops the old file.
        _run("partial", address(oft), EID);
        assertFalse(vm.exists(string.concat(dir, "2-block-libraries.json")));
    }

    function test_CutOff_NoLiveLaneWritesNothing() public {
        string memory dir = _run("no-lane", address(oft), 30184);
        assertFalse(vm.exists(dir));
    }

    /// @dev The files are written before the run reports the chain.
    function test_CutOff_OldOFTFallsBackToBridgePause() public {
        OldOFTStub old = new OldOFTStub(address(endpoint), pauser);
        endpoint.setMockDelegate(address(old), safe);
        CutOffChainHarness script = _script("old");
        vm.expectRevert(
            "test has no lane pause yet: step 1 is the whole-bridge pause (pauseBridge)"
        );
        script.cutOff("test", address(old), EID);
        string memory dir = "cache/oft-controls-test/old/30367/test/";
        string memory raw = vm.readFile(string.concat(dir, "1-pause-bridge-tx.json"));
        assertEq(vm.parseJsonBytes(raw, ".data"), abi.encodeCall(BeHYPEOFT.pauseBridge, ()));
        assertTrue(vm.exists(string.concat(dir, "2-block-libraries.json")));
    }

    function test_CutOff_PauserWithoutGasOrNoPauserReverts() public {
        vm.prank(owner);
        oft.setRole(safe, 1, false);
        vm.deal(pauser, 0.0001 ether);
        CutOffChainHarness script = _script("no-gas");
        vm.expectRevert("test: no pauser can send the pause now");
        script.cutOff("test", address(oft), EID);
        vm.prank(owner);
        oft.setRole(pauser, 1, false);
        vm.expectRevert("test: no pauser can send the pause now");
        script.cutOff("test", address(oft), EID);
    }

    function test_CutOff_RevertsWhenSenderCannotAct() public {
        endpoint.setMockDelegate(address(oft), owner);
        vm.mockCall(
            address(endpoint),
            abi.encodeWithSignature("delegates(address)", address(oft)),
            abi.encode(safe)
        );
        CutOffChainHarness script = _script("wrong-delegate");
        vm.expectRevert();
        script.cutOff("test", address(oft), EID);
        assertFalse(
            vm.exists("cache/oft-controls-test/wrong-delegate/30367/test/2-block-libraries.json")
        );
    }

    function test_CutOff_OldReceiveLibraryInGracePeriodReverts() public {
        vm.startPrank(safe);
        endpoint.setSendLibrary(address(oft), EID, blocked);
        endpoint.setReceiveLibrary(address(oft), EID, blocked, 0);
        vm.stopPrank();
        endpoint.setGrace(address(0xDEF), block.number + 10);
        CutOffChainHarness script = _script("grace");
        vm.expectRevert(
            "an old receive library is still valid: clear it with setReceiveLibraryTimeout"
        );
        script.cutOff("test", address(oft), EID);
    }

    /// @dev The adapter reads pausers from the RoleRegistry and skips the ones it has revoked.
    function test_CutOff_AdapterSkipsRevokedPauser() public {
        BeHYPEOFTAdapter adapter = beHYPEOFTAdapter;
        vm.etch(address(lzEndpoint), address(endpoint).code);
        LibraryEndpointMock(address(lzEndpoint)).setMockDelegate(address(adapter), safe);
        vm.prank(guardian);
        adapter.setPeer(EID, bytes32(uint256(1)));
        vm.prank(admin);
        roleRegistry.grantRole(keccak256("PROTOCOL_PAUSER"), safe);
        vm.prank(guardian);
        adapter.revokePauser(pauser);
        string memory dir = _run("adapter", address(adapter), EID);
        assertFalse(vm.exists(string.concat(dir, "1-pause-lane-tx.json")));
        string memory file = string.concat("1-pause-lane-safe-", vm.toString(safe), ".json");
        assertTrue(vm.exists(string.concat(dir, file)));
        assertTrue(adapter.isLanePaused(EID));
    }

    function test_CutOff_RejectsInvalidEid() public {
        CutOffChainHarness script = _script("eid");
        vm.expectRevert("COMPROMISED_EID is not an EID");
        script.cutOff("test", address(oft), 0);
        vm.expectRevert("COMPROMISED_EID is not an EID");
        script.cutOff("test", address(oft), uint256(type(uint32).max) + 1 + EID);
    }

    function _script(string memory name) internal returns (CutOffChainHarness) {
        return new CutOffChainHarness(string.concat("cache/oft-controls-test/", name, "/"));
    }

    function _run(string memory name, address app, uint32 eid) internal returns (string memory) {
        _script(name).cutOff("test", app, eid);
        return
            string.concat("cache/oft-controls-test/", name, "/", vm.toString(uint256(eid)), "/test/");
    }
}
