// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.27;

import { console2 } from "@forge-std/console2.sol";
import { VmSafe } from "@forge-std/Vm.sol";
import { OllaCore } from "src/core/OllaCore.sol";
import { BaseScript } from "../base/BaseScript.s.sol";

/// @title DeployOllaCoreImplementation
/// @notice Deploys only the OllaCore implementation contract and records its address
///         in the deployment artifact. Core-only: does not touch any other satellite or proxy.
/// @dev Deployment and governance schedule/execute are clearly separate. This script only
///      deploys the implementation; use PrintOllaCoreUpgradePayload to generate the separate
///      schedule/execute timelock payloads.
/// @dev Safe by default: refuses to deploy unless run with --broadcast (or --resume). Never
///      broadcasts in a plain view/dry-run or in tests.
contract DeployOllaCoreImplementation is BaseScript {
    bytes32 internal constant _IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    function run() external {
        string memory env = _deployEnv();

        address coreProxy =
            _addrOrDeployment("CORE", "OllaCoreProxy", "CORE missing (set CORE env or deploy OllaCoreProxy first)");

        if (!vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) && !vm.isContext(VmSafe.ForgeContext.ScriptResume)) {
            console2.log("env", env);
            console2.log("chainId", block.chainid);
            console2.log("core.proxy", coreProxy);
            console2.log("core.currentImplementation", _proxyImplementation(coreProxy));
            console2.log("");
            console2.log("next.action", "blocked_requires_broadcast");
            console2.log(
                "next.step", "Run with --broadcast and PRIVATE_KEY to deploy the OllaCore implementation on-chain."
            );
            return;
        }

        uint256 pk = _privateKey();
        address deployer = vm.addr(pk);

        console2.log("env", env);
        console2.log("chainId", block.chainid);
        console2.log("deployer", deployer);
        console2.log("");
        console2.log("=== Deploying OllaCore implementation ===");
        console2.log("");

        vm.startBroadcast(pk);
        address coreImpl = address(new OllaCore());
        vm.stopBroadcast();

        console2.log("OllaCore.newImplementation", coreImpl);
        console2.log("OllaCore.currentImplementation", _proxyImplementation(coreProxy));
        console2.log("OllaCore.codeChanged", _codeDiffers(coreImpl, _proxyImplementation(coreProxy)));
        console2.log("");

        _setDeploymentAddress(env, "OllaCoreImplementation", coreImpl);

        console2.log("=== OllaCore implementation deployed ===");
        console2.log("next.step", "Run PrintOllaCoreUpgradePayload to generate the schedule/execute payloads.");
    }

    function _proxyImplementation(address proxy) internal view returns (address impl) {
        bytes32 value = vm.load(proxy, _IMPLEMENTATION_SLOT);
        impl = address(uint160(uint256(value)));
        return impl;
    }

    function _codeDiffers(address a, address b) internal view returns (bool) {
        if (a == b) return false;
        if (a.code.length == 0 || b.code.length == 0) return true;
        return a.codehash != b.codehash;
    }
}
