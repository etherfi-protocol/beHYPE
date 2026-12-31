// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {BeHYPE} from "src/BeHYPE.sol";
import {BeHYPEOFT} from "src/BeHYPEOFT.sol";
import {BeHYPEOFTAdapter} from "src/BeHYPEOFTAdapter.sol";

interface IApp {
    function endpoint() external view returns (address);
    function token() external view returns (address);
    function decimalConversionRate() external view returns (uint256);
}

/**
 * @notice Deploys the OFT controls implementations. HyperEVM (999) gets BeHYPEOFTAdapter and
 * BeHYPE; Optimism (10) gets BeHYPEOFT. The constructor arguments come from the live proxies, and
 * the script reads the immutables back before it returns.
 *
 *   forge script script/oft-controls/DeployImpl.s.sol --rpc-url $HYPEREVM_RPC \
 *     --ledger --sender <deployer> --broadcast --verify
 *
 * On HyperEVM the deployer must use big blocks; see README.md in this folder.
 * Pass the printed addresses to UpgradeBatch.s.sol as ADAPTER_IMPL and BEHYPE_IMPL, or OFT_IMPL.
 */
contract DeployImpl is Script {
    function run() external returns (address first, address second) {
        string memory cfg =
            vm.readFile(vm.envOr("OFT_CONTROLS_CONFIG", string("config/oft-controls.json")));
        if (block.chainid == 999) return _hyperEVM(cfg);
        if (block.chainid == 10) return (_optimism(cfg), address(0));
        revert("DeployImpl supports HyperEVM (999) and Optimism (10)");
    }

    function _hyperEVM(string memory cfg) private returns (address adapterImpl, address tokenImpl) {
        IApp adapter = IApp(vm.parseJsonAddress(cfg, ".hyperEVM.adapter"));
        address token = vm.parseJsonAddress(cfg, ".hyperEVM.token");
        require(adapter.token() == token, "config token is not the adapter's token");

        vm.startBroadcast();
        adapterImpl = address(new BeHYPEOFTAdapter(token, adapter.endpoint()));
        tokenImpl = address(new BeHYPE());
        vm.stopBroadcast();

        _check(adapterImpl, address(adapter));
        require(IApp(adapterImpl).token() == token, "adapter implementation token mismatch");
        require(tokenImpl.code.length != 0, "no code at the BeHYPE implementation");
        console.log("ADAPTER_IMPL", adapterImpl);
        console.log("BEHYPE_IMPL", tokenImpl);
    }

    function _optimism(string memory cfg) private returns (address oftImpl) {
        IApp oft = IApp(vm.parseJsonAddress(cfg, ".optimism.oft"));
        vm.startBroadcast();
        oftImpl = address(new BeHYPEOFT(oft.endpoint()));
        vm.stopBroadcast();
        _check(oftImpl, address(oft));
        console.log("OFT_IMPL", oftImpl);
    }

    function _check(address impl, address proxy) private view {
        require(impl.code.length != 0, "no code at the implementation");
        require(IApp(impl).endpoint() == IApp(proxy).endpoint(), "endpoint mismatch");
        uint256 rate = IApp(proxy).decimalConversionRate();
        require(IApp(impl).decimalConversionRate() == rate, "decimal conversion rate mismatch");
    }
}
