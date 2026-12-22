// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {OFTAdapterUpgradeable} from "lib/devtools/packages/oft-evm-upgradeable/contracts/oft/OFTAdapterUpgradeable.sol";
import {UUPSUpgradeable} from "lib/openzeppelin-contracts-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";
import {IRoleRegistry} from "./interfaces/IRoleRegistry.sol";
import {PausableUpgradeable} from "lib/openzeppelin-contracts-upgradeable/contracts/utils/PausableUpgradeable.sol";
import {OFTControls} from "src/OFTControls.sol";

// Role checks before events call the RoleRegistry through view functions (STATICCALL),
// which cannot reenter.
// forge-lint: disable-start(reentrancy-events)

/// @notice OFTAdapter uses a deployed ERC-20 token and SafeERC20 to interact with the OFTCore
/// contract.
/// @dev OFTControls adds the incident-response controls. Roles come from the RoleRegistry:
/// PROTOCOL_PAUSER pauses, PROTOCOL_GUARDIAN unpauses, and the OFT_* roles below hold the new
/// controls.
contract BeHYPEOFTAdapter is
    OFTAdapterUpgradeable,
    UUPSUpgradeable,
    PausableUpgradeable,
    OFTControls
{

    error NotAuthorized();
    error AggregateInboundCapExceeded();
    error InvalidAggregateInboundCap();

    event AggregateInboundCapSet(uint256 limit, uint256 window);
    event PauserRevocationSet(address indexed holder, bool indexed timed, bool revoked);

    bytes32 public constant OFT_PAUSER_UNTIL = keccak256("OFT_PAUSER_UNTIL");
    bytes32 public constant OFT_BLACKLISTER = keccak256("OFT_BLACKLISTER");
    bytes32 public constant OFT_WHITELISTER = keccak256("OFT_WHITELISTER");
    bytes32 public constant OFT_MESSAGE_OPERATOR = keccak256("OFT_MESSAGE_OPERATOR");
    bytes32 public constant OFT_EMERGENCY_GUARDIAN = keccak256("OFT_EMERGENCY_GUARDIAN");

    /// @custom:storage-location erc7201:etherfi.storage.BeHYPEOFTAdapter.AggregateInbound
    struct AggregateInboundStorage {
        RateLimit bucket;
    }

    // ERC-7201 slot of "etherfi.storage.BeHYPEOFTAdapter.AggregateInbound"
    bytes32 private constant AGGREGATE_INBOUND_STORAGE_LOCATION =
        0x998b43e99a525c514ebdc35ff35dc08bd78e7e67a859cd76f3f05c2c57f7af00;

    /// @custom:storage-location erc7201:etherfi.storage.BeHYPEOFTAdapter.PauserRevocation
    struct PauserRevocationStorage {
        mapping(address holder => mapping(bool timed => bool revoked)) revoked;
    }

    // ERC-7201 slot of "etherfi.storage.BeHYPEOFTAdapter.PauserRevocation"
    bytes32 private constant PAUSER_REVOCATION_STORAGE_LOCATION =
        0x9c98354543886381203f3372e93c4995681b4ccfdf52d40a0ccf32516f656400;

    IRoleRegistry public roleRegistry;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(
        address _token,
        address _lzEndpoint
    ) OFTAdapterUpgradeable(_token, _lzEndpoint) {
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
    ) internal virtual override whenNotPaused() returns (uint256 amountSentLD, uint256 amountReceivedLD) {
        _requireLaneOpen(_dstEid);
        _requireAllowlisted(_from);
        (amountSentLD, amountReceivedLD) = super._debit(_from, _amountLD, _minAmountLD, _dstEid);
        _checkAndUpdateRateLimit(_dstEid, false, amountSentLD);
    }

    /// @dev Counts every unlock against the lane limit and the aggregate inbound cap, then pays the
    /// recipient or, if the recipient is blocked, the escrow.
    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override whenNotPaused() returns (uint256 amountReceivedLD) {
        _requireLaneOpen(_srcEid);
        _checkAndUpdateRateLimit(_srcEid, true, _amountLD);
        if (!_consume(_getAggregateInboundStorage().bucket, _amountLD)) {
            revert AggregateInboundCapExceeded();
        }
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

    /// @notice True while the bridge is paused by `pauseBridge` or `pauseBridgeUntil`. The native
    /// beHYPE token reads this to stop minting during a bridge pause.
    function bridgePaused() external view returns (bool) {
        return paused() || _isPausedUntil();
    }

    // ---------------------------------------------------------------------------------------------
    // Aggregate inbound cap
    // ---------------------------------------------------------------------------------------------

    function aggregateInboundCap() external view returns (RateLimit memory) {
        return _getAggregateInboundStorage().bucket;
    }

    /// @return inFlight Usage left in the window after decay.
    /// @return available Amount all lanes together can unlock now; `type(uint256).max` when the cap
    /// is off.
    function getAggregateAmountCanBeReceived()
        external
        view
        returns (uint256 inFlight, uint256 available)
    {
        return _available(_getAggregateInboundStorage().bucket);
    }

    /// @notice Sets one inbound budget across all source chains, on top of the per-lane limits. A
    /// zero window turns the cap off.
    function setAggregateInboundCap(uint256 limit, uint256 window) external {
        _checkControlOwner();
        if (window == 0 && limit != 0) revert InvalidAggregateInboundCap();
        RateLimit storage bucket = _getAggregateInboundStorage().bucket;
        _consume(bucket, 0);
        bucket.limit = limit;
        bucket.window = window;
        emit AggregateInboundCapSet(limit, window);
    }

    // ---------------------------------------------------------------------------------------------
    // Pauser revocation
    // ---------------------------------------------------------------------------------------------

    /// @notice True if `holder` can no longer use the PAUSER role (`timed` false) or the timed
    /// pause (`timed` true) on this adapter.
    function isPauserRevoked(address holder, bool timed) public view returns (bool) {
        return _getPauserRevocationStorage().revoked[holder][timed];
    }

    /**
     * @notice Stops `holder` from pausing this adapter, without waiting for the RoleRegistry
     * owner's timelock. It covers `pauseBridge` and lane pause (`timed` false) or
     * `pauseBridgeUntil` (`timed` true). The RoleRegistry grant itself, and
     * `RoleRegistry.pauseProtocol`, do not change.
     */
    function revokePauser(address holder, bool timed) external {
        _checkControlRole(ControlRole.UNPAUSER);
        _setPauserRevoked(holder, timed, true);
    }

    function restorePauser(address holder, bool timed) external {
        _checkControlOwner();
        _setPauserRevoked(holder, timed, false);
    }

    function _setPauserRevoked(address holder, bool timed, bool revoked) private {
        _getPauserRevocationStorage().revoked[holder][timed] = revoked;
        emit PauserRevocationSet(holder, timed, revoked);
    }

    // ---------------------------------------------------------------------------------------------
    // OFTControls hooks
    // ---------------------------------------------------------------------------------------------

    function _checkControlOwner() internal view override {
        _checkOwner();
    }

    function _checkControlRole(ControlRole role) internal view override {
        if (role == ControlRole.PAUSER || role == ControlRole.PAUSER_UNTIL) {
            bool timed = role == ControlRole.PAUSER_UNTIL;
            if (isPauserRevoked(msg.sender, timed)) revert NotAuthorized();
        }
        if (!roleRegistry.hasRole(_registryRole(role), msg.sender)) revert NotAuthorized();
    }

    function _registryRole(ControlRole role) private view returns (bytes32) {
        if (role == ControlRole.PAUSER) return roleRegistry.PROTOCOL_PAUSER();
        if (role == ControlRole.UNPAUSER) return roleRegistry.PROTOCOL_GUARDIAN();
        if (role == ControlRole.PAUSER_UNTIL) return OFT_PAUSER_UNTIL;
        if (role == ControlRole.BLACKLISTER) return OFT_BLACKLISTER;
        if (role == ControlRole.WHITELISTER) return OFT_WHITELISTER;
        if (role == ControlRole.MESSAGE_OPERATOR) return OFT_MESSAGE_OPERATOR;
        return OFT_EMERGENCY_GUARDIAN;
    }

    function _controlEndpoint() internal view override returns (address) {
        return address(endpoint);
    }

    function _getAggregateInboundStorage()
        private
        pure
        returns (AggregateInboundStorage storage $)
    {
        assembly ("memory-safe") {
            $.slot := AGGREGATE_INBOUND_STORAGE_LOCATION
        }
    }

    function _getPauserRevocationStorage()
        private
        pure
        returns (PauserRevocationStorage storage $)
    {
        assembly ("memory-safe") {
            $.slot := PAUSER_REVOCATION_STORAGE_LOCATION
        }
    }

    function _authorizeUpgrade(
        address /* newImplementation */
    ) internal view override {
        roleRegistry.onlyProtocolUpgrader(msg.sender);
    }
}
// forge-lint: disable-end(reentrancy-events)
