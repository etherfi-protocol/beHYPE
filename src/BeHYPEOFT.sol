// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {OFTUpgradeable} from "lib/devtools/packages/oft-evm-upgradeable/contracts/oft/OFTUpgradeable.sol";
import {UUPSUpgradeable} from "lib/openzeppelin-contracts-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";
import {EnumerableRoles} from "lib/solady/src/auth/EnumerableRoles.sol";
import {PausableUpgradeable} from "lib/openzeppelin-contracts-upgradeable/contracts/utils/PausableUpgradeable.sol";
import {OFTControls} from "src/OFTControls.sol";
import {RateLimiterBaseUpgradeable} from
    "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/rate-limiter/RateLimiterBaseUpgradeable.sol";

/// @notice OFT is an ERC-20 token that extends the OFTCore contract.
/// @dev Roles stay in this contract's Solady EnumerableRoles: ids 1 to 5 follow the ControlRole
/// order (PROTOCOL_PAUSER, PROTOCOL_UNPAUSER, BLACKLISTER, WHITELISTER, MESSAGE_OPERATOR). The
/// owner configures the LayerZero modules.
contract BeHYPEOFT is
    OFTUpgradeable,
    UUPSUpgradeable,
    EnumerableRoles,
    PausableUpgradeable,
    OFTControls
{

    error OnlyOwner();
    error NotAuthorized();

    uint256 public constant PROTOCOL_PAUSER = 1;
    uint256 public constant PROTOCOL_UNPAUSER = 2;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _lzEndpoint) OFTUpgradeable(_lzEndpoint) RateLimiterBaseUpgradeable(0) {
        _disableInitializers();
    }

    function initialize(
        string memory _name,
        string memory _symbol,
        address _owner
    ) public initializer {
        __Ownable_init(_owner);
        __OFT_init(_name, _symbol, _owner);
        __UUPSUpgradeable_init();
        __Pausable_init();
    }

    function setRole(address holder, uint256 role, bool active) public payable override {
        if (msg.sender != owner()) revert OnlyOwner();
        super._setRole(holder, role, active);
    }

    function pauseBridge() external {
        if (!hasRole(msg.sender, PROTOCOL_PAUSER)) revert NotAuthorized();
        _pause();
    }

    function unpauseBridge() external {
        if (!hasRole(msg.sender, PROTOCOL_UNPAUSER)) revert NotAuthorized();
        _unpause();
    }

    function _debit(
        address _from,
        uint256 _amountLD,
        uint256 _minAmountLD,
        uint32 _dstEid
    )
        internal
        virtual
        override
        whenNotPaused()
        onlyAllowlisted(_from)
        returns (uint256 amountSentLD, uint256 amountReceivedLD)
    {
        _requireLaneNotPaused(_dstEid);
        (amountSentLD, amountReceivedLD) = super._debit(_from, _amountLD, _minAmountLD, _dstEid);
        _outflow(_dstEid, _from, amountSentLD);
    }

    /// @dev Mints to the escrow instead of a blocked recipient.
    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override whenNotPaused() returns (uint256 amountReceivedLD) {
        _requireLaneNotPaused(_srcEid);
        _inflow(_srcEid, _to, _amountLD);
        address recipient = _redirectCredit(_to, _amountLD);
        super._credit(recipient, _amountLD, _srcEid);
        return recipient == _to ? _amountLD : 0;
    }

    /// @dev A holder-to-holder transfer needs both sides allowlisted. Mint and burn are the bridge
    /// paths, which `_debit` and `_credit` check.
    function _update(address from, address to, uint256 value) internal virtual override {
        if (from != address(0) && to != address(0)) {
            if (!isAllowlisted(from)) revert NotAllowlisted(from, allowlistMode());
            if (!isAllowlisted(to)) revert NotAllowlisted(to, allowlistMode());
        }
        super._update(from, to, value);
    }

    function _checkControlAdmin() internal view override {
        if (msg.sender != owner()) revert OnlyOwner();
    }

    function _checkControlRole(ControlRole role) internal view override {
        if (!hasRole(msg.sender, uint256(role) + 1)) revert NotAuthorized();
    }

    function _controlEndpoint() internal view override returns (address) {
        return address(endpoint);
    }

    function _controlToken() internal view override returns (address) {
        return address(this);
    }

    function _authorizeUpgrade(
        address /* newImplementation */
    ) internal view override {
        if (msg.sender != owner()) revert OnlyOwner();
    }

}
