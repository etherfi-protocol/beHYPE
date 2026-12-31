// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {OFTAdapterUpgradeable} from "lib/devtools/packages/oft-evm-upgradeable/contracts/oft/OFTAdapterUpgradeable.sol";
import {UUPSUpgradeable} from "lib/openzeppelin-contracts-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";
import {IRoleRegistry} from "./interfaces/IRoleRegistry.sol";
import {PausableUpgradeable} from "lib/openzeppelin-contracts-upgradeable/contracts/utils/PausableUpgradeable.sol";
import {OFTControls} from "src/OFTControls.sol";
import {RateLimiterBaseUpgradeable} from
    "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/rate-limiter/RateLimiterBaseUpgradeable.sol";

/// @notice OFTAdapter uses a deployed ERC-20 token and SafeERC20 to interact with the OFTCore contract.
/// @dev Roles come from the RoleRegistry: PROTOCOL_PAUSER pauses, PROTOCOL_GUARDIAN unpauses and
/// revokes pausers on this adapter, the OFT_* roles edit the lists and run the endpoint
/// operations, and the RoleRegistry owner (BeHYPETimelock) configures the LayerZero modules, so
/// the upgrade batch can set them.
contract BeHYPEOFTAdapter is
    OFTAdapterUpgradeable,
    UUPSUpgradeable,
    PausableUpgradeable,
    OFTControls
{

    /// @custom:storage-location erc7201:etherfi.storage.BeHYPEOFTAdapter.RevokedPausers
    struct RevokedPausersStorage {
        mapping(address account => bool revoked) revoked;
    }

    // ERC-7201 slot of "etherfi.storage.BeHYPEOFTAdapter.RevokedPausers"
    bytes32 private constant REVOKED_PAUSERS_STORAGE_LOCATION =
        0x160cb7cd1c4cf71c5d942ebf5738f67351e613fff921ef12145f8b2fa4da5300;

    event PauserRevoked(address indexed account);
    event PauserRestored(address indexed account);

    error NotAuthorized();
    error NotPauser(address account);
    error PauserNotRevoked(address account);

    /// @notice Rate limiter id that counts every unlock across all source chains. EIDs are uint32.
    uint256 public constant AGGREGATE_INBOUND_ID = uint256(type(uint32).max) + 1;
    bytes32 public constant OFT_BLACKLISTER = keccak256("OFT_BLACKLISTER");
    bytes32 public constant OFT_WHITELISTER = keccak256("OFT_WHITELISTER");
    bytes32 public constant OFT_MESSAGE_OPERATOR = keccak256("OFT_MESSAGE_OPERATOR");

    IRoleRegistry public roleRegistry;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(
        address _token,
        address _lzEndpoint
    ) OFTAdapterUpgradeable(_token, _lzEndpoint) RateLimiterBaseUpgradeable(0) {
        _disableInitializers();
    }

    function initialize(address _owner, address _roleRegistry) public initializer {
        __Ownable_init(_owner);
        __OFTAdapter_init(_owner);
        __UUPSUpgradeable_init();
        __Pausable_init();

        roleRegistry = IRoleRegistry(_roleRegistry);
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

    /// @dev Counts the unlock against the lane and the aggregate limit, and pays the escrow
    /// instead of a blocked recipient.
    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override whenNotPaused() returns (uint256 amountReceivedLD) {
        _requireLaneNotPaused(_srcEid);
        // A transfer to address zero reverts, which would leave the message stuck in the endpoint.
        if (_to == address(0)) _to = address(0xdead);
        _inflow(_srcEid, _to, _amountLD);
        _inflow(AGGREGATE_INBOUND_ID, _to, _amountLD);
        address recipient = _redirectCredit(_to, _amountLD);
        super._credit(recipient, _amountLD, _srcEid);
        return recipient == _to ? _amountLD : 0;
    }


    function pauseBridge() external {
        _checkControlRole(ControlRole.PAUSER);
        _pause();
    }

    function unpauseBridge() external {
        if (!roleRegistry.hasRole(roleRegistry.PROTOCOL_GUARDIAN(), msg.sender)) revert NotAuthorized();
        _unpause();
    }

    /// @notice Stops `account` pausing this adapter, with PROTOCOL_GUARDIAN and no timelock delay.
    /// @dev Only the RoleRegistry owner (BeHYPETimelock) can change RoleRegistry roles, so the
    /// revocation is stored here and covers this adapter only: `account` keeps PROTOCOL_PAUSER for
    /// the rest of beHYPE until the RoleRegistry owner revokes it.
    function revokePauser(address account) external {
        _checkControlRole(ControlRole.UNPAUSER);
        bool pauser = roleRegistry.hasRole(roleRegistry.PROTOCOL_PAUSER(), account);
        if (!pauser || isPauserRevoked(account)) revert NotPauser(account);
        _getRevokedPausersStorage().revoked[account] = true;
        // The calls before this are RoleRegistry views (STATICCALL), which cannot reenter.
        // forge-lint: disable-next-line(reentrancy-events)
        emit PauserRevoked(account);
    }

    /// @notice Lets a revoked pauser pause this adapter again. RoleRegistry owner only.
    function restorePauser(address account) external {
        _checkControlAdmin();
        if (!isPauserRevoked(account)) revert PauserNotRevoked(account);
        _getRevokedPausersStorage().revoked[account] = false;
        // The calls before this are RoleRegistry views (STATICCALL), which cannot reenter.
        // forge-lint: disable-next-line(reentrancy-events)
        emit PauserRestored(account);
    }

    function isPauserRevoked(address account) public view returns (bool) {
        return _getRevokedPausersStorage().revoked[account];
    }

    function _checkControlAdmin() internal view override {
        roleRegistry.onlyProtocolUpgrader(msg.sender);
    }

    function _checkControlRole(ControlRole role) internal view override {
        if (role == ControlRole.PAUSER && isPauserRevoked(msg.sender)) revert NotAuthorized();
        if (!roleRegistry.hasRole(_registryRole(role), msg.sender)) revert NotAuthorized();
    }

    function _registryRole(ControlRole role) private view returns (bytes32) {
        if (role == ControlRole.PAUSER) return roleRegistry.PROTOCOL_PAUSER();
        if (role == ControlRole.UNPAUSER) return roleRegistry.PROTOCOL_GUARDIAN();
        if (role == ControlRole.BLACKLISTER) return OFT_BLACKLISTER;
        if (role == ControlRole.WHITELISTER) return OFT_WHITELISTER;
        return OFT_MESSAGE_OPERATOR;
    }

    function _controlEndpoint() internal view override returns (address) {
        return address(endpoint);
    }

    function _controlToken() internal view override returns (address) {
        return address(innerToken);
    }

    function _authorizeUpgrade(
        address /* newImplementation */
    ) internal view override {
        roleRegistry.onlyProtocolUpgrader(msg.sender);
    }

    function _getRevokedPausersStorage() private pure returns (RevokedPausersStorage storage $) {
        assembly ("memory-safe") {
            $.slot := REVOKED_PAUSERS_STORAGE_LOCATION
        }
    }
}
