// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";

import {HookTest} from "./utils/HookTest.sol";

/// @notice Gas of a swap through the test router, with and without the hook. Results are written to
///         `snapshots/GasTest.json` by `forge test --match-contract Gas --isolate`.
contract GasTest is HookTest {
    PoolKey internal plainKey;

    function setUp() public override {
        super.setUp();
        plainKey = PoolKey(currency0, currency1, 500, TICK_SPACING, IHooks(address(0)));
        manager.initialize(plainKey, SQRT_PRICE_3000);
        addLiquidity(plainKey, LIQUIDITY);

        // Warm both pools so neither pays first-swap storage costs.
        doSwap(plainKey, false, -1 ether);
        doSwap(poolKey, false, -1 ether);
        vm.roll(block.number + 1);
        doSwap(poolKey, false, -1 ether);
    }

    function test_gas_swapWithoutHook() public {
        vm.startSnapshotGas("swap, static pool without hook");
        doSwap(plainKey, false, -3000 ether);
        vm.stopSnapshotGas();
    }

    function test_gas_swapLaterInBlock() public {
        vm.startSnapshotGas("swap, hook, later in block, no tax");
        doSwap(poolKey, false, -3000 ether);
        vm.stopSnapshotGas();
    }

    function test_gas_swapFirstInBlock() public {
        vm.roll(block.number + 1);
        vm.startSnapshotGas("swap, hook, first in block (observation), no tax");
        doSwap(poolKey, false, -3000 ether);
        vm.stopSnapshotGas();
    }

    function test_gas_swapFirstInBlockWithTax() public {
        vm.roll(block.number + 1);
        setPriorityFee(1 gwei);
        vm.startSnapshotGas("swap, hook, first in block (observation), with tax");
        doSwap(poolKey, false, -3000 ether);
        vm.stopSnapshotGas();
    }
}
