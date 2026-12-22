// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20PermitUpgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20PermitUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IRoleRegistry} from "./interfaces/IRoleRegistry.sol";
import {IBeHYPEToken} from "./interfaces/IBeHYPE.sol";

interface IBridgePause {
    function bridgePaused() external view returns (bool);
}

contract BeHYPE is IBeHYPEToken, ERC20PermitUpgradeable, UUPSUpgradeable {

    error BridgePaused();

    event OFTAdapterUpdated(address oftAdapter);

    /* ========== STATE VARIABLES ========== */

    address public stakingCore;
    IRoleRegistry public roleRegistry;
    address public withdrawManager;
    
    /* ========== CONSTANTS ========== */
    
    /// @dev Storage slot for hyperCore deployer address for linking with a HyperCore deployment
    bytes32 public constant HYPERCORE_DEPLOYER = keccak256("HyperCore deployer");

    /// @custom:storage-location erc7201:etherfi.storage.BeHYPE.BridgePause
    struct BridgePauseStorage {
        address oftAdapter;
    }

    // ERC-7201 slot of "etherfi.storage.BeHYPE.BridgePause"
    bytes32 private constant BRIDGE_PAUSE_STORAGE_LOCATION =
        0x6ae7a6bf42db151dbde7fd9ad20d515c04b1f81a9246a354ec610697aeff4b00;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }
    
    function initialize(
        string calldata name,
        string calldata symbol,
        address _roleRegistry,
        address _stakingCore,
        address _withdrawManager) public initializer {
        __UUPSUpgradeable_init();
        __ERC20_init(name, symbol);
        __ERC20Permit_init(name);

        roleRegistry = IRoleRegistry(_roleRegistry);
        stakingCore = _stakingCore;
        withdrawManager = _withdrawManager;
    }

    /* ========== MAIN FUNCTIONS ========== */

    /// @dev Reverts while the OFT adapter's bridge pause or timed pause is on, so a bridge incident
    /// also stops new beHYPE from staking.
    function mint(address to, uint256 amount) external {
        if (msg.sender != stakingCore) revert Unauthorized();
        address adapter = oftAdapter();
        if (adapter != address(0) && IBridgePause(adapter).bridgePaused()) revert BridgePaused();
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        if (msg.sender != withdrawManager) revert Unauthorized();
        _burn(from, amount);
    }

    function setStakingCore(address _stakingCore) external {
        roleRegistry.onlyProtocolUpgrader(msg.sender);
        stakingCore = _stakingCore;

        emit StakingCoreUpdated(stakingCore);
    }

    function setWithdrawManager(address _withdrawManager) external {
        roleRegistry.onlyProtocolUpgrader(msg.sender);
        withdrawManager = _withdrawManager;

        emit WithdrawManagerUpdated(withdrawManager);
    }

    /// @notice Sets the OFT adapter whose pause also stops minting. Zero turns the check off.
    function setOFTAdapter(address _oftAdapter) external {
        roleRegistry.onlyProtocolUpgrader(msg.sender);
        _getBridgePauseStorage().oftAdapter = _oftAdapter;

        // The only external call is the RoleRegistry view check above (STATICCALL), which cannot
        // reenter.
        // forge-lint: disable-next-line(reentrancy-events)
        emit OFTAdapterUpdated(_oftAdapter);
    }

    function oftAdapter() public view returns (address) {
        return _getBridgePauseStorage().oftAdapter;
    }

    function setFinalizer(address _finalizerUser) external {
        if (!roleRegistry.hasRole(roleRegistry.PROTOCOL_GUARDIAN(), msg.sender)) revert Unauthorized();
        
        bytes32 slot = HYPERCORE_DEPLOYER;
        assembly {
            sstore(slot, _finalizerUser)
        }
        
        emit FinalizerUserUpdated(_finalizerUser);
    }

    function getFinalizer() external view returns (address) {
        address finalizerUser;
        bytes32 slot = HYPERCORE_DEPLOYER;
        assembly {
            finalizerUser := sload(slot)
        }
        return finalizerUser;
    }

    function _getBridgePauseStorage() private pure returns (BridgePauseStorage storage $) {
        assembly ("memory-safe") {
            $.slot := BRIDGE_PAUSE_STORAGE_LOCATION
        }
    }

    function _authorizeUpgrade(
        address /* newImplementation */
    ) internal view override {
        roleRegistry.onlyProtocolUpgrader(msg.sender);
    }

}
