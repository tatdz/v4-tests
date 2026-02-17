// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {DynamicLimitOrderHook} from "../src/DynamicLimitOrderHook.sol";
import {IPoolManager} from "@uniswap/v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/utils/HookMiner.sol";

contract DeployDynamicLimitOrderHook is Script {
    // CREATE2 deployer — same on all EVM chains
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    function run() public {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);

        IPoolManager poolManager = IPoolManager(vm.envAddress("POOL_MANAGER"));
        string memory uri = "https://metadata.example.com/{id}.json";

        // Build the flags bitmask matching getHookPermissions()
        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG |
            Hooks.AFTER_INITIALIZE_FLAG  |
            Hooks.BEFORE_SWAP_FLAG       |
            Hooks.AFTER_SWAP_FLAG
        );

        // Mine a salt so that the CREATE2 address has the required flag bits
        bytes memory constructorArgs = abi.encode(poolManager, uri);
        (address hookAddress, bytes32 salt) = HookMiner.find(
            CREATE2_DEPLOYER,
            flags,
            type(DynamicLimitOrderHook).creationCode,
            constructorArgs
        );

        console2.log("Mined hook address:", hookAddress);
        console2.log("Salt:", vm.toString(salt));

        vm.startBroadcast(deployerPrivateKey);

        // Deploy with the mined salt via CREATE2
        DynamicLimitOrderHook hook = new DynamicLimitOrderHook{salt: salt}(poolManager, uri);

        require(address(hook) == hookAddress, "Hook address mismatch");

        vm.stopBroadcast();

        console2.log("DynamicLimitOrderHook deployed at:", address(hook));
        console2.log("beforeInitialize:", Hooks.hasPermission(IHooks(address(hook)), Hooks.BEFORE_INITIALIZE_FLAG));
        console2.log("afterInitialize: ", Hooks.hasPermission(IHooks(address(hook)), Hooks.AFTER_INITIALIZE_FLAG));
        console2.log("beforeSwap:      ", Hooks.hasPermission(IHooks(address(hook)), Hooks.BEFORE_SWAP_FLAG));
        console2.log("afterSwap:       ", Hooks.hasPermission(IHooks(address(hook)), Hooks.AFTER_SWAP_FLAG));
    }
}
