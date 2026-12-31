// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ControlsEndpointMock} from "test/mock/ControlsEndpointMock.sol";

/// @dev Adds EndpointV2's per-lane library settings for one OApp: a default library until the
/// delegate sets another, and LZ_SameValue on a repeat.
contract LibraryEndpointMock is ControlsEndpointMock {
    address public constant DEFAULT = address(0xDEF);
    address public constant blockedLibrary = address(0xB10C);

    error LZ_SameValue();

    mapping(address oapp => address delegate) public delegates;
    mapping(address oapp => mapping(uint32 eid => address lib)) public sendLibrary;
    mapping(address oapp => mapping(uint32 eid => address lib)) public receiveLibrary;
    address private _graceLib;
    uint256 private _graceExpiry;

    function setMockDelegate(address oapp, address delegate) external {
        delegates[oapp] = delegate;
    }

    function setGrace(address lib, uint256 expiry) external {
        (_graceLib, _graceExpiry) = (lib, expiry);
    }

    function setSendLibrary(address oapp, uint32 eid, address lib) external {
        _set(sendLibrary, oapp, eid, lib);
    }

    function setReceiveLibrary(address oapp, uint32 eid, address lib, uint256) external {
        _set(receiveLibrary, oapp, eid, lib);
        _graceExpiry = 0;
    }

    function getSendLibrary(address oapp, uint32 eid) external view returns (address) {
        return isDefaultSendLibrary(oapp, eid) ? DEFAULT : sendLibrary[oapp][eid];
    }

    function isDefaultSendLibrary(address oapp, uint32 eid) public view returns (bool) {
        return sendLibrary[oapp][eid] == address(0);
    }

    function getReceiveLibrary(address oapp, uint32 eid) public view returns (address, bool) {
        address lib = receiveLibrary[oapp][eid];
        return lib == address(0) ? (DEFAULT, true) : (lib, false);
    }

    function receiveLibraryTimeout(address, uint32) external view returns (address, uint256) {
        return (_graceLib, _graceExpiry);
    }

    function isValidReceiveLibrary(address oapp, uint32 eid, address lib)
        external
        view
        returns (bool)
    {
        (address current,) = getReceiveLibrary(oapp, eid);
        return lib == current || (lib == _graceLib && _graceExpiry > block.number);
    }

    function _set(
        mapping(address => mapping(uint32 => address)) storage libs,
        address oapp,
        uint32 eid,
        address lib
    ) private {
        if (msg.sender != delegates[oapp]) revert Unauthorized();
        if (libs[oapp][eid] == lib) revert LZ_SameValue();
        libs[oapp][eid] = lib;
    }
}
