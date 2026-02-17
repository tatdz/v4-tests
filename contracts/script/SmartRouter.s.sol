// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {SmartRouter} from "../src/SmartRouter.sol";
import {IPoolManager} from "@uniswap/v4-core/interfaces/IPoolManager.sol";

contract DeploySmartRouter is Script {
    function run() public returns (SmartRouter router) {
        IPoolManager poolManager = IPoolManager(vm.envAddress("POOL_MANAGER"));

        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        router = new SmartRouter(poolManager);
        vm.stopBroadcast();

        console2.log("SmartRouter deployed at:", address(router));
        console2.log("PoolManager:            ", address(poolManager));
    }
}
