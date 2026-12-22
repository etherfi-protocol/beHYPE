// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    AllowlistBaseUpgradeable
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/allowlist/AllowlistBaseUpgradeable.sol";
import {
    ILayerZeroEndpointV2,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {PairwiseRateLimiter} from "src/lib/PairwiseRateLimiter.sol";
import {PausableUntil} from "src/lib/PausableUntil.sol";

// Role and owner checks before events call the RoleRegistry through view functions
// (STATICCALL), which cannot reenter.
// forge-lint: disable-start(reentrancy-events)

interface IBlockedLibraryEndpoint {
    function blockedLibrary() external view returns (address);
}

/**
 * @title OFT controls
 * @notice Incident-response controls shared by the beHYPE OFT and the HyperEVM adapter. The design
 * follows the weETH `OFTControls` without the bridge fee. Every control is off after the upgrade,
 * so behavior does not change until governance turns a control on:
 * - Time-bound pause that ends on its own (`pauseBridgeUntil`).
 * - Per-lane pause next to the existing global pause.
 * - Blacklist and whitelist modes from the LayerZero allowlist module. Mode starts as Open.
 * - Escrow: bridged tokens for a blocked recipient go to one escrow address, so the message still
 *   executes.
 * - Per-lane outbound and inbound rate limits, with a floor a guardian can lower a limit to.
 * - Role-gated `skip`, `clear`, `nilify` and `burn` on the endpoint's inbound channel.
 * - A guardian switch that points one pathway at the endpoint's BlockedMessageLib.
 * @dev All new state lives in ERC-7201 namespaced storage, so no sequential slot moves.
 */
abstract contract OFTControls is PairwiseRateLimiter, PausableUntil, AllowlistBaseUpgradeable {
    /// @dev Roles the controls need. Each concrete contract maps these to its existing role system.
    enum ControlRole {
        PAUSER,
        UNPAUSER,
        PAUSER_UNTIL,
        BLACKLISTER,
        WHITELISTER,
        MESSAGE_OPERATOR,
        EMERGENCY_GUARDIAN
    }

    /// @custom:storage-location erc7201:etherfi.storage.OFTControls.LanePause
    struct LanePauseStorage {
        mapping(uint32 eid => bool paused) paused;
    }

    // ERC-7201 slot of "etherfi.storage.OFTControls.LanePause"
    bytes32 private constant LANE_PAUSE_STORAGE_LOCATION =
        0xf5e07c24aa97361d9e28da9bb4acbbff4c757b8632cfb9a116efef5271709000;

    /// @custom:storage-location erc7201:etherfi.storage.OFTControls.Escrow
    struct EscrowStorage {
        address escrow;
    }

    // ERC-7201 slot of "etherfi.storage.OFTControls.Escrow"
    bytes32 private constant ESCROW_STORAGE_LOCATION =
        0xf2658147a7b10195249e4f8aa0b3228ff5a4c05adc743b486607e14ef4c5fb00;

    /// @custom:storage-location erc7201:etherfi.storage.OFTControls.RateLimitFloors
    struct RateLimitFloorStorage {
        mapping(uint32 eid => mapping(bool inbound => uint256 floor)) floors;
    }

    // ERC-7201 slot of "etherfi.storage.OFTControls.RateLimitFloors"
    bytes32 private constant RATE_LIMIT_FLOOR_STORAGE_LOCATION =
        0xd13fb1ef899734a85bbb1fc45159a4fa16c551d1702c0c71813db1a84fc4aa00;

    event LanePauseSet(uint32 indexed eid, bool paused);
    event EscrowSet(address indexed escrow);
    /// @dev Same signature as the LayerZero ICreditRedirect event.
    event CreditRedirected(address indexed from, address indexed to, uint256 amountLD);
    event RateLimitFloorSet(uint32 indexed eid, bool indexed inbound, uint256 floor);

    error LanePaused(uint32 eid);
    error EscrowNotSet();
    error PauseUntilDurationNotSet();

    /// @dev Reverts unless the caller is the contract owner.
    function _checkControlOwner() internal view virtual;

    /// @dev Reverts unless the caller holds `role` in the concrete contract's role system.
    function _checkControlRole(ControlRole role) internal view virtual;

    /// @dev The LayerZero endpoint this OApp is registered on.
    function _controlEndpoint() internal view virtual returns (address);

    // ---------------------------------------------------------------------------------------------
    // Pause
    // ---------------------------------------------------------------------------------------------

    /**
     * @notice Pauses sends and receives until `pauseUntilDuration` has passed. The pause ends on
     * its own, so a guardian key can stop the bridge without being able to keep it stopped.
     */
    function pauseBridgeUntil() external {
        _checkControlRole(ControlRole.PAUSER_UNTIL);
        if (_getPausableUntilStorage().pauseUntilDuration == 0) revert PauseUntilDurationNotSet();
        _pauseUntil();
    }

    function unpauseBridgeUntil() external {
        _checkControlRole(ControlRole.UNPAUSER);
        _unpauseUntil();
    }

    function setPauseUntilDuration(uint256 duration) external {
        _checkControlOwner();
        _setPauseUntilDuration(duration);
    }

    function isLanePaused(uint32 eid) public view returns (bool) {
        return _getLanePauseStorage().paused[eid];
    }

    /// @notice Pauses one peer chain in both directions with PAUSER, unpauses it with UNPAUSER.
    function setLanePaused(uint32 eid, bool paused) external {
        _checkControlRole(paused ? ControlRole.PAUSER : ControlRole.UNPAUSER);
        _getLanePauseStorage().paused[eid] = paused;
        emit LanePauseSet(eid, paused);
    }

    // ---------------------------------------------------------------------------------------------
    // Allowlist and escrow
    // ---------------------------------------------------------------------------------------------

    function setAllowlistMode(AllowlistMode mode) external {
        _checkControlOwner();
        if (mode != AllowlistMode.Open && escrow() == address(0)) revert EscrowNotSet();
        _setAllowlistMode(mode);
    }

    function setBlacklisted(SetAllowlistParam[] calldata params) external {
        _checkControlRole(ControlRole.BLACKLISTER);
        _setBlacklisted(params);
    }

    function setWhitelisted(SetAllowlistParam[] calldata params) external {
        _checkControlRole(ControlRole.WHITELISTER);
        _setWhitelisted(params);
    }

    function escrow() public view returns (address) {
        return _getEscrowStorage().escrow;
    }

    /// @notice Sets where bridged tokens go when the recipient is blocked. It cannot be cleared
    /// while the allowlist is enforced.
    function setEscrow(address escrow_) external {
        _checkControlOwner();
        if (escrow_ == address(0) && allowlistMode() != AllowlistMode.Open) revert EscrowNotSet();
        _getEscrowStorage().escrow = escrow_;
        emit EscrowSet(escrow_);
    }

    // ---------------------------------------------------------------------------------------------
    // Rate limits
    // ---------------------------------------------------------------------------------------------

    /// @notice Sets one direction of one lane. A zero window removes the limit.
    function setRateLimit(uint32 eid, bool inbound, uint256 limit, uint256 window) external {
        _checkControlOwner();
        _setRateLimit(eid, inbound, limit, window);
    }

    function rateLimitFloor(uint32 eid, bool inbound) public view returns (uint256) {
        return _getRateLimitFloorStorage().floors[eid][inbound];
    }

    /// @notice Sets the lowest limit a guardian can lower a lane to. A zero floor turns guardian
    /// changes off for that lane.
    function setRateLimitFloor(uint32 eid, bool inbound, uint256 floor) external {
        _checkControlOwner();
        RateLimit storage lane = _rateLimit(eid, inbound);
        if (floor != 0 && (lane.window == 0 || floor > lane.limit)) revert InvalidRateLimit();
        _getRateLimitFloorStorage().floors[eid][inbound] = floor;
        emit RateLimitFloorSet(eid, inbound, floor);
    }

    /// @notice Lowers a lane limit, never below its floor and never to zero. The window and usage
    /// stay. Raising a limit stays with the owner.
    function lowerRateLimit(uint32 eid, bool inbound, uint256 limit) external {
        _checkControlRole(ControlRole.EMERGENCY_GUARDIAN);
        RateLimit storage lane = _rateLimit(eid, inbound);
        uint256 floor = rateLimitFloor(eid, inbound);
        if (floor == 0 || limit < floor || limit >= lane.limit || lane.window == 0) {
            revert InvalidRateLimit();
        }
        _setRateLimit(eid, inbound, limit, lane.window);
    }

    // ---------------------------------------------------------------------------------------------
    // Endpoint message operations
    // ---------------------------------------------------------------------------------------------

    /// @notice Skips the next inbound nonce from `origin.sender`.
    function skip(Origin calldata origin) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        _endpoint().skip(address(this), origin.srcEid, origin.sender, origin.nonce);
    }

    /// @notice Clears a verified payload without delivering it, so no tokens are credited for it.
    function clear(Origin calldata origin, bytes32 guid, bytes calldata message) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        _endpoint().clear(address(this), origin, guid, message);
    }

    /// @notice Marks a payload hash as nil, so DVNs must verify it again before it can execute.
    function nilify(Origin calldata origin, bytes32 payloadHash) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        _endpoint().nilify(address(this), origin.srcEid, origin.sender, origin.nonce, payloadHash);
    }

    /// @notice Removes a verified payload whose nonce the endpoint has already passed.
    function burn(Origin calldata origin, bytes32 payloadHash) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        _endpoint().burn(address(this), origin.srcEid, origin.sender, origin.nonce, payloadHash);
    }

    /**
     * @notice Points one direction of a pathway at the endpoint's BlockedMessageLib. An inbound
     * block has no grace period, so the old receive library stops verifying at once. A payload that
     * DVNs already verified can still execute; pause the lane to stop that.
     * @dev The endpoint emits the library change. Calling it again on a blocked pathway does not
     * revert. Undoing the block is an endpoint call by the owner or delegate, through the normal
     * process.
     */
    function blockPathway(uint32 eid, bool inbound) external {
        _checkControlRole(ControlRole.EMERGENCY_GUARDIAN);
        ILayerZeroEndpointV2 ep = _endpoint();
        address blocked = IBlockedLibraryEndpoint(address(ep)).blockedLibrary();
        if (inbound) _blockReceive(ep, eid, blocked);
        else _blockSend(ep, eid, blocked);
    }

    function _blockReceive(ILayerZeroEndpointV2 ep, uint32 eid, address blocked) private {
        (address active, bool isDefault) = ep.getReceiveLibrary(address(this), eid);
        if (active != blocked || isDefault) {
            ep.setReceiveLibrary(address(this), eid, blocked, 0);
            return;
        }
        // Already blocked: end any grace period that still lets the previous library verify.
        (address previous, uint256 expiry) = ep.receiveLibraryTimeout(address(this), eid);
        if (expiry > block.number) ep.setReceiveLibraryTimeout(address(this), eid, previous, 0);
    }

    function _blockSend(ILayerZeroEndpointV2 ep, uint32 eid, address blocked) private {
        address active = ep.getSendLibrary(address(this), eid);
        if (active != blocked || ep.isDefaultSendLibrary(address(this), eid)) {
            ep.setSendLibrary(address(this), eid, blocked);
        }
    }

    function _endpoint() private view returns (ILayerZeroEndpointV2) {
        return ILayerZeroEndpointV2(_controlEndpoint());
    }

    // ---------------------------------------------------------------------------------------------
    // Hooks for the concrete _debit and _credit
    // ---------------------------------------------------------------------------------------------

    /// @dev Shared by the send and receive paths for the same reason as `_checkAndUpdateRateLimit`.
    function _requireLaneOpen(uint32 eid) internal view {
        _requireNotPausedUntil();
        if (isLanePaused(eid)) revert LanePaused(eid);
    }

    function _requireAllowlisted(address user) internal view {
        if (!isAllowlisted(user)) revert NotAllowlisted(user, allowlistMode());
    }

    /// @dev Returns `to`, or the escrow when `to` is blocked.
    function _redirectCredit(address to, uint256 amountLD) internal returns (address) {
        if (isAllowlisted(to)) return to;
        address escrow_ = escrow();
        emit CreditRedirected(to, escrow_, amountLD);
        return escrow_;
    }

    // ---------------------------------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------------------------------

    function _getLanePauseStorage() private pure returns (LanePauseStorage storage $) {
        assembly ("memory-safe") {
            $.slot := LANE_PAUSE_STORAGE_LOCATION
        }
    }

    function _getEscrowStorage() private pure returns (EscrowStorage storage $) {
        assembly ("memory-safe") {
            $.slot := ESCROW_STORAGE_LOCATION
        }
    }

    function _getRateLimitFloorStorage() private pure returns (RateLimitFloorStorage storage $) {
        assembly ("memory-safe") {
            $.slot := RATE_LIMIT_FLOOR_STORAGE_LOCATION
        }
    }
}
// forge-lint: disable-end(reentrancy-events)
