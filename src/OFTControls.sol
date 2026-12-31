// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    AllowlistBaseUpgradeable
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/allowlist/AllowlistBaseUpgradeable.sol";
import {
    CreditRedirectBaseUpgradeable
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/credit-redirect/CreditRedirectBaseUpgradeable.sol";
import {
    RateLimiterBaseUpgradeable
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/rate-limiter/RateLimiterBaseUpgradeable.sol";
import {
    ILayerZeroEndpointV2,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {LanePause} from "src/LanePause.sol";

// Role and admin checks before events call the RoleRegistry through view functions
// (STATICCALL), which cannot reenter.
// forge-lint: disable-start(reentrancy-events)

/**
 * @title OFT controls
 * @notice Wires the LayerZero 4.0.27 allowlist, credit redirect and rate limiter modules and the
 * shared LanePause into the beHYPE OFT and the HyperEVM adapter, behind each contract's existing
 * role system. The only custom logic here is four endpoint pass-throughs for skip, clear, nilify
 * and burn.
 * @dev The rate limiter id is the peer EID.
 */
abstract contract OFTControls is
    LanePause,
    AllowlistBaseUpgradeable,
    CreditRedirectBaseUpgradeable,
    RateLimiterBaseUpgradeable
{
    /// @dev Roles the controls need. Each concrete contract maps them to its existing role system.
    enum ControlRole {
        PAUSER,
        UNPAUSER,
        BLACKLISTER,
        WHITELISTER,
        MESSAGE_OPERATOR
    }

    error CreditRedirectNotSet();

    /// @dev Reverts unless the caller may change control configuration.
    function _checkControlAdmin() internal view virtual;

    /// @dev Reverts unless the caller holds `role` in the concrete contract's role system.
    function _checkControlRole(ControlRole role) internal view virtual;

    /// @dev The LayerZero endpoint this OApp is registered on.
    function _controlEndpoint() internal view virtual returns (address);

    /// @notice Pauses one peer in both directions with PAUSER, unpauses it with UNPAUSER.
    function setLanePaused(uint32 eid, bool paused) external {
        _checkControlRole(paused ? ControlRole.PAUSER : ControlRole.UNPAUSER);
        _setLanePaused(eid, paused);
    }

    // ---------------------------------------------------------------------------------------------
    // LayerZero module setters behind the existing roles
    // ---------------------------------------------------------------------------------------------

    /// @notice Blacklist and Whitelist modes need an escrow first, so a blocked recipient's credit
    /// goes to the escrow instead of to the recipient.
    function setAllowlistMode(AllowlistMode mode) external {
        _checkControlAdmin();
        if (mode != AllowlistMode.Open) _requireEscrow(creditRedirectConfig().escrow);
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

    /// @notice Sets the escrow. It cannot be cleared while the allowlist is enforced.
    function setCreditRedirectConfig(CreditRedirectConfig calldata config) external {
        _checkControlAdmin();
        if (allowlistMode() != AllowlistMode.Open) _requireEscrow(config.escrow);
        _setCreditRedirectConfig(config);
    }

    function setRateLimitGlobalConfig(RateLimitGlobalConfig memory config) external {
        _checkControlAdmin();
        _setRateLimitGlobalConfig(config);
    }

    function setRateLimitConfigs(SetRateLimitConfigParam[] calldata params) external {
        _checkControlAdmin();
        _setRateLimitConfigs(params);
    }

    function setRateLimitStates(SetRateLimitStateParam[] calldata params) external {
        _checkControlAdmin();
        _setRateLimitStates(params);
    }

    function setRateLimitAddressExemptions(SetRateLimitAddressExemptionParam[] calldata params)
        external
    {
        _checkControlAdmin();
        _setRateLimitAddressExemptions(params);
    }

    function checkpointRateLimits(uint256[] calldata ids) external {
        _checkControlAdmin();
        _checkpointRateLimits(ids);
    }

    // ---------------------------------------------------------------------------------------------
    // Endpoint message operations (custom pass-through)
    // ---------------------------------------------------------------------------------------------

    function skip(Origin calldata origin) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        _endpoint().skip(address(this), origin.srcEid, origin.sender, origin.nonce);
    }

    function clear(Origin calldata origin, bytes32 guid, bytes calldata message) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        _endpoint().clear(address(this), origin, guid, message);
    }

    function nilify(Origin calldata origin, bytes32 payloadHash) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        _endpoint().nilify(address(this), origin.srcEid, origin.sender, origin.nonce, payloadHash);
    }

    function burn(Origin calldata origin, bytes32 payloadHash) external {
        _checkControlRole(ControlRole.MESSAGE_OPERATOR);
        _endpoint().burn(address(this), origin.srcEid, origin.sender, origin.nonce, payloadHash);
    }

    /// @dev Credit redirect reads this contract's own allowlist, never an external one.
    function _isAllowlisted(address user) internal view override returns (bool) {
        return isAllowlisted(user);
    }

    function _requireEscrow(address escrow) private pure {
        if (escrow == address(0)) revert CreditRedirectNotSet();
    }

    function _endpoint() private view returns (ILayerZeroEndpointV2) {
        return ILayerZeroEndpointV2(_controlEndpoint());
    }
}
// forge-lint: disable-end(reentrancy-events)
