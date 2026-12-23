// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {LayerZeroEndpointMock} from "test/mock/LayerZeroEndpointMock.sol";

/// @dev Adds the inbound channel operations the OFT controls call. Each call checks that the OApp
/// itself is the caller, as EndpointV2 does for an OApp without a delegate.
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

    ChannelCall public lastCall;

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
