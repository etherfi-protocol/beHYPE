// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {OFTUpgradeable} from "lib/devtools/packages/oft-evm-upgradeable/contracts/oft/OFTUpgradeable.sol";
import {UUPSUpgradeable} from "lib/openzeppelin-contracts-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";
import {EnumerableRoles} from "lib/solady/src/auth/EnumerableRoles.sol";
import {PausableUpgradeable} from "lib/openzeppelin-contracts-upgradeable/contracts/utils/PausableUpgradeable.sol";
import {ERC20Upgradeable} from
    "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {OFTControls} from "src/OFTControls.sol";

// The lint follows the shared OFTControls hooks into the adapter, which reads the
// RoleRegistry through view functions (STATICCALL). They cannot reenter.
// forge-lint: disable-start(reentrancy-events)

/// @notice OFT is an ERC-20 token that extends the OFTCore contract.
/// @dev OFTControls adds the incident-response controls. Roles stay in this contract's Solady
/// EnumerableRoles, which only the owner can set.
contract BeHYPEOFT is
    OFTUpgradeable,
    UUPSUpgradeable,
    EnumerableRoles,
    PausableUpgradeable,
    OFTControls
{

    error OnlyOwner();
    error NotAuthorized();
    error CannotRecoverFrom(address from);

    event FundsRecovered(address indexed from, address indexed to, uint256 amount);

    uint256 public constant PROTOCOL_PAUSER = 1;
    uint256 public constant PROTOCOL_UNPAUSER = 2;
    uint256 internal constant PAUSER_UNTIL = 3;
    uint256 internal constant BLACKLISTER = 4;
    uint256 internal constant WHITELISTER = 5;
    uint256 internal constant MESSAGE_OPERATOR = 6;
    uint256 internal constant EMERGENCY_GUARDIAN = 7;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _lzEndpoint) OFTUpgradeable(_lzEndpoint) {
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

    /// @notice Lets an unpauser remove a pauser (`timed` false) or a timed pauser (`timed` true)
    /// without waiting for the owner.
    function revokePauser(address holder, bool timed) external {
        if (!hasRole(msg.sender, PROTOCOL_UNPAUSER)) revert NotAuthorized();
        _setRole(holder, timed ? PAUSER_UNTIL : PROTOCOL_PAUSER, false);
    }

    /**
     * @notice Moves tokens out of a blacklisted address. Works only in Blacklist mode and only for
     * an address on the blacklist, so a mode change cannot expose other holders.
     */
    function recoverFunds(address _from, address _to, uint256 _amount) external {
        _checkControlOwner();
        if (allowlistMode() != AllowlistMode.Blacklist || !isBlacklisted(_from)) {
            revert CannotRecoverFrom(_from);
        }
        if (_to == address(0)) revert ERC20InvalidReceiver(address(0));
        // Calls the ERC20 update directly, because this contract's _update blocks a blacklisted
        // sender.
        ERC20Upgradeable._update(_from, _to, _amount);
        emit FundsRecovered(_from, _to, _amount);
    }

    function _debit(
        address _from,
        uint256 _amountLD,
        uint256 _minAmountLD,
        uint32 _dstEid
    ) internal virtual override whenNotPaused() returns (uint256 amountSentLD, uint256 amountReceivedLD) {
        _requireLaneOpen(_dstEid);
        _requireAllowlisted(_from);
        (amountSentLD, amountReceivedLD) = super._debit(_from, _amountLD, _minAmountLD, _dstEid);
        _checkAndUpdateRateLimit(_dstEid, false, amountSentLD);
    }

    /// @dev Mints to the recipient or, if the recipient is blocked, to the escrow.
    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override whenNotPaused() returns (uint256 amountReceivedLD) {
        _requireLaneOpen(_srcEid);
        _checkAndUpdateRateLimit(_srcEid, true, _amountLD);
        address recipient = _redirectCredit(_to, _amountLD);
        super._credit(recipient, _amountLD, _srcEid);
        return recipient == _to ? _amountLD : 0;
    }

    /// @dev A holder-to-holder transfer needs both sides allowlisted. Mint and burn skip the check:
    /// the paths that mint or burn (`_debit`, `_credit`) check the allowlist themselves.
    function _update(address from, address to, uint256 value) internal virtual override {
        if (from != address(0) && to != address(0)) {
            _requireAllowlisted(from);
            _requireAllowlisted(to);
        }
        super._update(from, to, value);
    }

    function _checkControlOwner() internal view override {
        if (msg.sender != owner()) revert OnlyOwner();
    }

    /// @dev Role ids 1 to 7 follow the ControlRole order, from PROTOCOL_PAUSER to
    /// EMERGENCY_GUARDIAN.
    function _checkControlRole(ControlRole role) internal view override {
        if (!hasRole(msg.sender, uint256(role) + 1)) revert NotAuthorized();
    }

    function _controlEndpoint() internal view override returns (address) {
        return address(endpoint);
    }

    function _authorizeUpgrade(
        address /* newImplementation */
    ) internal view override {
        if (msg.sender != owner()) revert OnlyOwner();
    }

}
// forge-lint: disable-end(reentrancy-events)
