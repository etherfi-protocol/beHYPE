// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/Script.sol";
import {GnosisHelpers} from "script/utils/GnosisHelpers.sol";

/// @notice Simulates calls from their real sender and writes them as Safe Transaction Builder files.
abstract contract SafeBundles is GnosisHelpers {
    struct Call {
        address target;
        bytes data;
        string note;
    }

    /// @notice Runs `calls` on the local fork as `sender` and reverts with the first failure.
    function runAs(address sender, Call[] memory calls) public {
        for (uint256 i = 0; i < calls.length; ++i) {
            vm.prank(sender);
            (bool ok, bytes memory ret) = calls[i].target.call(calls[i].data);
            if (!ok) {
                console.log("call reverted:", calls[i].note);
                assembly ("memory-safe") {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    /// @dev Tests override this, so they never touch the real output folder.
    function _out() internal view virtual returns (string memory);

    /// @dev Removes an earlier run's file, so a failed run leaves no file to propose.
    function _removeOutput(string memory file) internal {
        string memory path = string.concat(_out(), file);
        if (vm.exists(path)) vm.removeFile(path);
    }

    /// @dev Reads one word. The first result is false when `app` has no such getter.
    function _readUint(address app, bytes memory data) internal view returns (bool, uint256) {
        (bool ok, bytes memory ret) = app.staticcall(data);
        if (!ok || ret.length != 32) return (false, 0);
        return (true, abi.decode(ret, (uint256)));
    }

    function _writeBundle(string memory file, address safe, Call[] memory calls) internal {
        if (calls.length == 0) return;
        string memory json = _getGnosisHeader(vm.toString(block.chainid), addressToHex(safe));
        for (uint256 i = 0; i < calls.length; ++i) {
            json = string.concat(
                json,
                _getGnosisTransaction(
                    addressToHex(calls[i].target),
                    iToHex(calls[i].data),
                    "0",
                    i + 1 == calls.length
                )
            );
            console.log("  %s: %s", i + 1, calls[i].note);
        }
        vm.writeFile(string.concat(_out(), file), json);
        console.log("wrote %s%s (Safe %s)", _out(), file, safe);
    }
}
