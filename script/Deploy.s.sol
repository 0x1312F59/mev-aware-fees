// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";

import {MevAwareFeeHook} from "../src/MevAwareFeeHook.sol";
import {HookMiner} from "./HookMiner.sol";

/// @notice Deploys `MevAwareFeeHook` through the deterministic deployment proxy at an address that encodes
///         its permissions.
///
///         POOL_MANAGER=<address> forge script script/Deploy.s.sol \
///             --rpc-url <network> --account <keystore> --broadcast --verify
///
///         The fee and tax parameters can be overridden with BASE_FEE, FEE_PER_TICK, MAX_FEE, EWMA_WEIGHT,
///         TAX_THRESHOLD_WEI and TAX_MULTIPLIER; see docs/parameters.md for how to choose them.
contract Deploy is Script {
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    uint160 internal constant FLAGS = Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG
        | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;

    function run() external returns (MevAwareFeeHook hook) {
        IPoolManager manager = IPoolManager(vm.envAddress("POOL_MANAGER"));
        MevAwareFeeHook.Config memory config = configFromEnv();

        bytes memory initCode =
            abi.encodePacked(type(MevAwareFeeHook).creationCode, abi.encode(manager, config));
        (address expected, bytes32 salt) = HookMiner.find(CREATE2_DEPLOYER, FLAGS, initCode);

        vm.broadcast();
        hook = new MevAwareFeeHook{salt: salt}(manager, config);
        require(address(hook) == expected, "Deploy: unexpected hook address");

        console2.log("MevAwareFeeHook:", address(hook));
    }

    function configFromEnv() public view returns (MevAwareFeeHook.Config memory) {
        return MevAwareFeeHook.Config({
            baseFee: uint24(vm.envOr("BASE_FEE", uint256(500))),
            feePerTick: uint24(vm.envOr("FEE_PER_TICK", uint256(100))),
            maxFee: uint24(vm.envOr("MAX_FEE", uint256(10_000))),
            ewmaWeight: uint24(vm.envOr("EWMA_WEIGHT", uint256(125_000))),
            taxThreshold: uint64(vm.envOr("TAX_THRESHOLD_WEI", uint256(0.001 gwei))),
            taxMultiplier: uint64(vm.envOr("TAX_MULTIPLIER", uint256(1_000_000)))
        });
    }
}
