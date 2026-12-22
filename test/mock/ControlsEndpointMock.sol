// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {LayerZeroEndpointMock} from "test/mock/LayerZeroEndpointMock.sol";

/// @dev Adds the endpoint calls the OFT controls make: inbound channel operations and library
/// selection. Each call checks that the OApp itself is the caller, as EndpointV2 does for an OApp
/// without a delegate.
contract ControlsEndpointMock is LayerZeroEndpointMock {
    struct ChannelCall {
        bytes4 selector;
        address oapp;
        uint32 srcEid;
        bytes32 sender;
        uint64 nonce;
        bytes32 data;
    }

    error Unauthorized();
    error SameValue();

    address public constant DEFAULT_SEND_LIB = address(0x5e4d);
    address public constant DEFAULT_RECEIVE_LIB = address(0x4ec1);
    address public immutable blockedLibrary = address(0xb10c);

    ChannelCall public lastCall;
    mapping(address oapp => mapping(uint32 eid => address lib)) public sendLibrary;
    mapping(address oapp => mapping(uint32 eid => address lib)) public receiveLibrary;
    mapping(address oapp => mapping(uint32 eid => address lib)) public timeoutLib;
    mapping(address oapp => mapping(uint32 eid => uint256 expiry)) public timeoutExpiry;

    function skip(address oapp, uint32 srcEid, bytes32 sender, uint64 nonce) external {
        _record(this.skip.selector, oapp, srcEid, sender, nonce, bytes32(0));
    }

    function clear(address oapp, OriginParam calldata origin, bytes32 guid, bytes calldata message)
        external
    {
        bytes32 payload = keccak256(abi.encodePacked(guid, message));
        _record(this.clear.selector, oapp, origin.srcEid, origin.sender, origin.nonce, payload);
    }

    function nilify(address oapp, uint32 srcEid, bytes32 sender, uint64 nonce, bytes32 payloadHash)
        external
    {
        _record(this.nilify.selector, oapp, srcEid, sender, nonce, payloadHash);
    }

    function burn(address oapp, uint32 srcEid, bytes32 sender, uint64 nonce, bytes32 payloadHash)
        external
    {
        _record(this.burn.selector, oapp, srcEid, sender, nonce, payloadHash);
    }

    function getSendLibrary(address oapp, uint32 eid) external view returns (address) {
        address lib = sendLibrary[oapp][eid];
        return lib == address(0) ? DEFAULT_SEND_LIB : lib;
    }

    function isDefaultSendLibrary(address oapp, uint32 eid) external view returns (bool) {
        return sendLibrary[oapp][eid] == address(0);
    }

    function getReceiveLibrary(address oapp, uint32 eid) external view returns (address, bool) {
        address lib = receiveLibrary[oapp][eid];
        return lib == address(0) ? (DEFAULT_RECEIVE_LIB, true) : (lib, false);
    }

    function receiveLibraryTimeout(address oapp, uint32 eid)
        external
        view
        returns (address, uint256)
    {
        return (timeoutLib[oapp][eid], timeoutExpiry[oapp][eid]);
    }

    function setSendLibrary(address oapp, uint32 eid, address lib) external {
        if (msg.sender != oapp) revert Unauthorized();
        if (sendLibrary[oapp][eid] == lib) revert SameValue();
        sendLibrary[oapp][eid] = lib;
    }

    function setReceiveLibrary(address oapp, uint32 eid, address lib, uint256 gracePeriod)
        external
    {
        if (msg.sender != oapp) revert Unauthorized();
        address old = receiveLibrary[oapp][eid];
        if (old == lib) revert SameValue();
        receiveLibrary[oapp][eid] = lib;
        timeoutLib[oapp][eid] = gracePeriod == 0 ? address(0) : old;
        timeoutExpiry[oapp][eid] = gracePeriod == 0 ? 0 : block.number + gracePeriod;
    }

    function setReceiveLibraryTimeout(address oapp, uint32 eid, address lib, uint256 expiry)
        external
    {
        if (msg.sender != oapp) revert Unauthorized();
        timeoutLib[oapp][eid] = expiry == 0 ? address(0) : lib;
        timeoutExpiry[oapp][eid] = expiry;
    }

    function _record(
        bytes4 selector,
        address oapp,
        uint32 srcEid,
        bytes32 sender,
        uint64 nonce,
        bytes32 data
    ) private {
        if (msg.sender != oapp) revert Unauthorized();
        lastCall = ChannelCall(selector, oapp, srcEid, sender, nonce, data);
    }
}

struct OriginParam {
    uint32 srcEid;
    bytes32 sender;
    uint64 nonce;
}
