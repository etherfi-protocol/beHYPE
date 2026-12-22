// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// Callers check roles through RoleRegistry view functions (STATICCALL) before these
// events, and a STATICCALL cannot reenter.
// forge-lint: disable-start(reentrancy-events)

/**
 * @title PairwiseRateLimiter
 * @notice Outbound and inbound rate limits per peer endpoint id, with the same decay logic as the
 * weETH OFT `PairwiseRateLimiter`. Differences:
 * - State lives in ERC-7201 namespaced storage. The beHYPE adapter keeps `roleRegistry` in slot 0,
 *   so a sequential mapping would collide with it.
 * - A lane with a zero window has no limit. beHYPE has no limits today, so the upgrade keeps every
 *   lane open until governance sets one. A zero limit with a nonzero window blocks the lane.
 * - One setter and one event per lane direction instead of config arrays, to fit the OFT under the
 *   24,576 byte limit.
 * @dev Usage decays linearly over the window, the same as the LayerZero RateLimiter.
 */
abstract contract PairwiseRateLimiter {
    struct RateLimit {
        uint256 amountInFlight;
        uint256 lastUpdated;
        uint256 limit;
        uint256 window;
    }

    /// @custom:storage-location erc7201:etherfi.storage.OFTControls.RateLimits
    struct RateLimitStorage {
        mapping(uint32 dstEid => RateLimit limit) outbound;
        mapping(uint32 srcEid => RateLimit limit) inbound;
    }

    // ERC-7201 slot of "etherfi.storage.OFTControls.RateLimits"
    bytes32 private constant RATE_LIMIT_STORAGE_LOCATION =
        0x050146f76a65e640358d681290bebb001f0fa140a4f9bd93460672f0f8858200;

    event RateLimitSet(uint32 indexed peerEid, bool indexed inbound, uint256 limit, uint256 window);

    error OutboundRateLimitExceeded();
    error InboundRateLimitExceeded();
    error InvalidRateLimit();

    /// @notice The stored rate limit for one direction of one lane.
    function rateLimits(uint32 peerEid, bool inbound) external view returns (RateLimit memory) {
        return _rateLimit(peerEid, inbound);
    }

    /// @return inFlight Usage left in the window after decay.
    /// @return available Amount that can move now; `type(uint256).max` when the lane has no limit.
    function getAmountAvailable(uint32 peerEid, bool inbound)
        external
        view
        returns (uint256 inFlight, uint256 available)
    {
        return _available(_rateLimit(peerEid, inbound));
    }

    /// @dev Checkpoints usage at the old rate before the new limit applies, so a change is not
    /// retroactive. A zero window removes the limit and needs a zero limit.
    function _setRateLimit(uint32 peerEid, bool inbound, uint256 limit, uint256 window) internal {
        if (window == 0 && limit != 0) revert InvalidRateLimit();
        RateLimit storage rl = _rateLimit(peerEid, inbound);
        _consume(rl, 0);
        rl.limit = limit;
        rl.window = window;
        emit RateLimitSet(peerEid, inbound, limit, window);
    }

    /// @dev One function for both directions, so the compiler keeps it out of line in the send and
    /// receive paths. Inlining it there runs the OFT `send` dispatcher out of stack.
    function _checkAndUpdateRateLimit(uint32 eid, bool inbound, uint256 amount) internal {
        if (_consume(_rateLimit(eid, inbound), amount)) return;
        if (inbound) revert InboundRateLimitExceeded();
        revert OutboundRateLimitExceeded();
    }

    function _rateLimit(uint32 eid, bool inbound) internal view returns (RateLimit storage) {
        RateLimitStorage storage $ = _getRateLimitStorage();
        return inbound ? $.inbound[eid] : $.outbound[eid];
    }

    /// @dev Takes `amount` from `rl` if it fits. Returns false and leaves storage unchanged if it
    /// does not.
    function _consume(RateLimit storage rl, uint256 amount) internal returns (bool) {
        if (rl.window == 0) return true;
        (uint256 inFlight, uint256 available) = _available(rl);
        if (amount > available) return false;
        rl.amountInFlight = inFlight + amount;
        rl.lastUpdated = block.timestamp;
        return true;
    }

    function _available(RateLimit storage rl)
        internal
        view
        returns (uint256 inFlight, uint256 available)
    {
        uint256 window = rl.window;
        if (window == 0) return (0, type(uint256).max);
        uint256 limit = rl.limit;
        uint256 elapsed = block.timestamp - rl.lastUpdated;
        // Decay follows the chain clock; validator drift of a few seconds moves it by a negligible
        // amount.
        // forge-lint: disable-start(block-timestamp)
        if (elapsed >= window) return (0, limit);
        uint256 decay = (limit * elapsed) / window;
        uint256 used = rl.amountInFlight;
        inFlight = used <= decay ? 0 : used - decay;
        available = limit <= inFlight ? 0 : limit - inFlight;
        // forge-lint: disable-end(block-timestamp)
    }

    function _getRateLimitStorage() private pure returns (RateLimitStorage storage $) {
        assembly ("memory-safe") {
            $.slot := RATE_LIMIT_STORAGE_LOCATION
        }
    }
}
// forge-lint: disable-end(reentrancy-events)
