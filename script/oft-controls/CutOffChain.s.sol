// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/Script.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {SafeBundles} from "script/oft-controls/SafeBundles.sol";
import {IEnumerableRoles} from "script/oft-controls/OFTControlsBatchBuilder.sol";
import {BeHYPEOFTAdapter} from "src/BeHYPEOFTAdapter.sol";
import {OFTControls} from "src/OFTControls.sol";

interface IEndpointExtras {
    function delegates(address oapp) external view returns (address);
    function blockedLibrary() external view returns (address);
}

interface ILiveOFT {
    function endpoint() external view returns (address);
    function peers(uint32 eid) external view returns (bytes32);
    function paused() external view returns (bool);
    function pauseBridge() external;
}

/**
 * @notice Prepares the transactions that cut one chain off from the chain in COMPROMISED_EID, and
 * simulates each one from its real sender. It never broadcasts. Run cut-off-chain.sh to cover every
 * chain in config/production.json; script/oft-controls/README.md has the incident steps.
 *
 *   CHAIN=optimism COMPROMISED_EID=30367 forge script script/oft-controls/CutOffChain.s.sol \
 *     --rpc-url $OPTIMISM_RPC
 *
 * Files go to output/oft-controls/cut-off/<eid>/<chain>/:
 * - 1-pause-lane-tx.json: to, value and data for a pauser key
 * - 1-pause-lane-safe-<address>.json: the same call as a bundle, for each Safe that can pause
 * - 2-block-libraries.json: the LayerZero delegate Safe's bundle
 * A chain without the lane pause gets 1-pause-bridge-* files instead, which stop every lane. The run
 * reverts after it writes the files if the chain needs attention.
 */
contract CutOffChain is SafeBundles {
    /// Several times the gas of one pause, to cover base fee moves and rollup data fees.
    uint256 internal constant PAUSE_GAS = 400_000;
    uint256 internal constant MIN_PAUSER_BALANCE = 0.001 ether;

    string private _dir;

    function run() external {
        string memory chain = vm.envString("CHAIN");
        string memory cfg = vm.readFile("config/production.json");
        bool lockbox = keccak256(bytes(chain)) == keccak256("hyperEVM");
        address app = vm.parseJsonAddress(
            cfg, lockbox ? ".addresses.BeHYPEOFTAdapter" : ".addresses.BeHYPEOFT"
        );
        uint256 own = vm.parseJsonUint(cfg, string.concat(".layerZero.", chain, ".eid"));
        require(
            ILayerZeroEndpointV2(ILiveOFT(app).endpoint()).eid() == own,
            string.concat("the RPC is not for ", chain)
        );
        cutOff(chain, app, vm.envUint("COMPROMISED_EID"));
    }

    function cutOff(string memory chain, address app, uint256 rawEid) public {
        require(rawEid != 0 && rawEid <= type(uint32).max, "COMPROMISED_EID is not an EID");
        // forge-lint: disable-next-line(unsafe-typecast)
        uint32 eid = uint32(rawEid);
        _dir = string.concat(_root(), vm.toString(rawEid), "/", chain, "/");
        if (vm.exists(_dir)) vm.removeDir(_dir, true);
        if (ILiveOFT(app).peers(eid) == 0) {
            console.log("RESULT %s: no live lane to EID %s", chain, rawEid);
            return;
        }
        vm.createDir(_dir, true);

        (bool hasLanePause,) = _lanePaused(app, eid);
        bool canPause = _pause(app, eid, hasLanePause);
        _blockLibraries(app, eid);

        require(canPause, string.concat(chain, ": no pauser can send the pause now"));
        require(
            hasLanePause,
            string.concat(
                chain, " has no lane pause yet: step 1 is the whole-bridge pause (pauseBridge)"
            )
        );
        console.log("RESULT %s: ready", chain);
    }

    // ---------------------------------------------------------------------------------------------
    // Step 1: pause
    // ---------------------------------------------------------------------------------------------

    /// @return canPause Whether the pause is already on, or a pauser can send it now.
    function _pause(address app, uint32 eid, bool lane) private returns (bool canPause) {
        if (_stopped(app, eid, lane)) {
            console.log("STEP 1: already paused, nothing to send");
            return true;
        }
        Call[] memory calls = new Call[](1);
        calls[0] = lane
            ? Call(app, abi.encodeCall(OFTControls.setLanePaused, (eid, true)), "setLanePaused")
            : Call(app, abi.encodeCall(ILiveOFT.pauseBridge, ()), "pauseBridge (every lane)");
        console.log("STEP 1: %s", calls[0].note);
        console.log("  to   %s", app);
        console.log("  data %s", vm.toString(calls[0].data));

        address[] memory pausers = _pausers(app);
        for (uint256 i = 0; i < pausers.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            runAs(pausers[i], calls);
            require(_stopped(app, eid, lane), "the pause did not take effect");
            vm.revertToState(snapshot);
            string memory file = lane ? "1-pause-lane-" : "1-pause-bridge-";
            if (_reportPauser(pausers[i], calls, file)) canPause = true;
        }
        if (pausers.length != 0) runAs(pausers[0], calls);
    }

    /// @return usable False for a key without the gas to send the pause.
    function _reportPauser(address pauser, Call[] memory calls, string memory file)
        private
        returns (bool usable)
    {
        if (_isSafe(pauser)) {
            _writeBundle(string.concat(file, "safe-", vm.toString(pauser), ".json"), pauser, calls);
            return true;
        }
        string memory json = string.concat(
            '{"to":"',
            vm.toString(calls[0].target),
            '","value":"0","data":"',
            vm.toString(calls[0].data),
            '"}'
        );
        vm.writeFile(string.concat(_dir, file, "tx.json"), json);
        uint256 fee = PAUSE_GAS * block.basefee;
        usable = pauser.balance >= (fee > MIN_PAUSER_BALANCE ? fee : MIN_PAUSER_BALANCE);
        console.log("  pauser key %s, balance %s wei", pauser, pauser.balance);
        if (!usable) console.log("  WARNING: pauser key %s has too little gas to send it", pauser);
    }

    /// @dev The adapter reads PROTOCOL_PAUSER from the RoleRegistry and keeps its own revocations.
    /// The OFT stores it as role 1.
    function _pausers(address app) private view returns (address[] memory pausers) {
        address target = app;
        uint256 role = 1;
        (bool lockbox, uint256 registry) = _readUint(app, abi.encodeWithSignature("roleRegistry()"));
        if (lockbox) {
            target = address(uint160(registry));
            role = uint256(keccak256("PROTOCOL_PAUSER"));
        }
        pausers = IEnumerableRoles(target).roleHolders(role);
        uint256 n;
        for (uint256 i = 0; i < pausers.length; ++i) {
            (bool ok, uint256 revoked) =
                _readUint(app, abi.encodeCall(BeHYPEOFTAdapter.isPauserRevoked, (pausers[i])));
            if (!ok || revoked == 0) pausers[n++] = pausers[i];
        }
        assembly ("memory-safe") {
            mstore(pausers, n)
        }
    }

    function _stopped(address app, uint32 eid, bool lane) private view returns (bool paused) {
        if (!lane) return ILiveOFT(app).paused();
        (, paused) = _lanePaused(app, eid);
    }

    function _lanePaused(address app, uint32 eid) private view returns (bool exists, bool paused) {
        uint256 value;
        (exists, value) = _readUint(app, abi.encodeWithSignature("isLanePaused(uint32)", eid));
        paused = value != 0;
    }

    // ---------------------------------------------------------------------------------------------
    // Step 2: block the LayerZero libraries
    // ---------------------------------------------------------------------------------------------

    function _blockLibraries(address app, uint32 eid) private {
        ILayerZeroEndpointV2 ep = ILayerZeroEndpointV2(ILiveOFT(app).endpoint());
        address delegate = IEndpointExtras(address(ep)).delegates(app);
        address blocked = IEndpointExtras(address(ep)).blockedLibrary();
        address oldLib = _acceptedReceiveLibrary(ep, app, eid, blocked);
        Call[] memory calls = _libraryCalls(ep, app, eid, blocked);
        if (calls.length == 0) {
            console.log("STEP 2: libraries already blocked, nothing to send");
        } else {
            console.log("STEP 2: block the libraries from the LayerZero delegate %s", delegate);
            if (!_isSafe(delegate)) console.log("  WARNING: the delegate is not a Safe");
            runAs(delegate, calls);
        }
        require(ep.getSendLibrary(app, eid) == blocked, "the send library is not blocked");
        (address receiveLib,) = ep.getReceiveLibrary(app, eid);
        require(receiveLib == blocked, "the receive library is not blocked");
        require(
            oldLib == blocked || !ep.isValidReceiveLibrary(app, eid, oldLib),
            "an old receive library is still valid: clear it with setReceiveLibraryTimeout"
        );
        _writeBundle("2-block-libraries.json", delegate, calls);
    }

    /// @dev The endpoint reverts with LZ_SameValue on a library that is already set.
    function _libraryCalls(ILayerZeroEndpointV2 ep, address app, uint32 eid, address blocked)
        private
        view
        returns (Call[] memory calls)
    {
        bool send =
            ep.isDefaultSendLibrary(app, eid) || ep.getSendLibrary(app, eid) != blocked;
        (address receiveLib, bool isDefault) = ep.getReceiveLibrary(app, eid);
        bool receive_ = isDefault || receiveLib != blocked;
        calls = new Call[]((send ? 1 : 0) + (receive_ ? 1 : 0));
        if (send) {
            bytes memory data = abi.encodeCall(ep.setSendLibrary, (app, eid, blocked));
            calls[0] = Call(address(ep), data, "setSendLibrary to the blocked library");
        }
        if (receive_) {
            bytes memory data = abi.encodeCall(ep.setReceiveLibrary, (app, eid, blocked, 0));
            calls[calls.length - 1] =
                Call(address(ep), data, "setReceiveLibrary to the blocked library");
        }
    }

    /// @dev The library that can verify messages now, or the one a grace period still accepts.
    function _acceptedReceiveLibrary(
        ILayerZeroEndpointV2 ep,
        address app,
        uint32 eid,
        address blocked
    ) private view returns (address lib) {
        (lib,) = ep.getReceiveLibrary(app, eid);
        if (lib != blocked) return lib;
        (address oldLib, uint256 expiry) = ep.receiveLibraryTimeout(app, eid);
        if (expiry > block.number) lib = oldLib;
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _isSafe(address account) private view returns (bool ok) {
        uint256 threshold;
        (ok, threshold) = _readUint(account, abi.encodeWithSignature("getThreshold()"));
        ok = ok && threshold != 0;
    }

    /// @dev Tests override this, so they never touch the real output folder.
    function _root() internal view virtual returns (string memory) {
        return "output/oft-controls/cut-off/";
    }

    function _out() internal view override returns (string memory) {
        return _dir;
    }
}
