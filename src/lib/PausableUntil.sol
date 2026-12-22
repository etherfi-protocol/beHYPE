// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// Callers check roles through RoleRegistry view functions (STATICCALL) before these
// events, and a STATICCALL cannot reenter.
// forge-lint: disable-start(reentrancy-events)

/**
 * @title PausableUntil
 * @notice A pause that ends on its own after `pauseUntilDuration`. Same logic and storage slot as
 * the weETH OFT `PausableUntil`, so both tokens behave the same way.
 * @dev A pauser cannot pause again until its previous pause and a one day cooldown have passed, so
 * one key cannot keep the bridge stopped. The pause and its expiry follow the chain clock; the
 * shortest duration is eight hours, so a few seconds of validator drift do not matter.
 */
abstract contract PausableUntil {
    struct PausableUntilStorage {
        uint256 pausedUntil;
        uint256 pauseUntilDuration;
        mapping(address pauser => uint256 timestamp) lastPauseTimestamp;
    }

    // keccak256("pausableUntil.storage")
    bytes32 private constant PAUSABLE_UNTIL_STORAGE_SLOT =
        0x2c7e4bc092c2002f0baaf2f47367bc442b098266b43d189dafe4cb25f1e1fea2;

    uint256 public constant MIN_PAUSE_DURATION = 8 hours;
    uint256 public constant MAX_PAUSE_DURATION = 3 days;
    uint256 public constant PAUSER_UNTIL_COOLDOWN = 1 days;

    event PauseUntilDurationSet(uint256 pauseUntilDuration);
    event PausedUntil(uint256 pausedUntil);
    event UnpausedUntil();

    error ContractPausedUntil(uint256 pausedUntil);
    error ContractNotPausedUntil();
    error PauserCooldownStillActive();
    error InvalidPauseUntilDuration();

    function pausedUntil() external view returns (uint256) {
        return _getPausableUntilStorage().pausedUntil;
    }

    function pauseUntilDuration() external view returns (uint256) {
        return _getPausableUntilStorage().pauseUntilDuration;
    }

    function lastPauseTimestamp(address pauser) external view returns (uint256) {
        return _getPausableUntilStorage().lastPauseTimestamp[pauser];
    }

    function _isPausedUntil() internal view returns (bool) {
        // forge-lint: disable-next-line(block-timestamp)
        return _getPausableUntilStorage().pausedUntil >= block.timestamp;
    }

    function _requireNotPausedUntil() internal view {
        if (_isPausedUntil()) revert ContractPausedUntil(_getPausableUntilStorage().pausedUntil);
    }

    function _pauseUntil() internal {
        _requireNotPausedUntil();
        PausableUntilStorage storage $ = _getPausableUntilStorage();
        uint256 duration = $.pauseUntilDuration;
        uint256 cooldownEnd = $.lastPauseTimestamp[msg.sender] + duration + PAUSER_UNTIL_COOLDOWN;
        // forge-lint: disable-next-line(block-timestamp)
        if (cooldownEnd > block.timestamp) revert PauserCooldownStillActive();
        $.pausedUntil = block.timestamp + duration;
        $.lastPauseTimestamp[msg.sender] = block.timestamp;
        emit PausedUntil($.pausedUntil);
    }

    function _unpauseUntil() internal {
        if (!_isPausedUntil()) revert ContractNotPausedUntil();
        _getPausableUntilStorage().pausedUntil = 0;
        emit UnpausedUntil();
    }

    function _setPauseUntilDuration(uint256 duration) internal {
        if (duration < MIN_PAUSE_DURATION || duration > MAX_PAUSE_DURATION) {
            revert InvalidPauseUntilDuration();
        }
        _getPausableUntilStorage().pauseUntilDuration = duration;
        emit PauseUntilDurationSet(duration);
    }

    function _getPausableUntilStorage() internal pure returns (PausableUntilStorage storage $) {
        assembly ("memory-safe") {
            $.slot := PAUSABLE_UNTIL_STORAGE_SLOT
        }
    }
}
// forge-lint: disable-end(reentrancy-events)
