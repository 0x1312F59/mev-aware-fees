// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {Deployers} from "v4-core/test/utils/Deployers.sol";

import {MevAwareFeeHook} from "../../src/MevAwareFeeHook.sol";

/// @notice Shared setup: a fresh PoolManager, the hook at an address that encodes its permissions, and an
///         ETH/token pool at a price of 3,000 tokens per ETH with full-range liquidity.
abstract contract HookTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint160 internal constant HOOK_FLAGS = Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG
        | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;

    int24 internal constant TICK_SPACING = 60;
    int24 internal constant FULL_RANGE_LOWER = -887220; // TickMath.MIN_TICK rounded to the spacing
    int24 internal constant FULL_RANGE_UPPER = 887220;

    /// @dev sqrt(3000) × 2^96: 3,000 token1 per ETH, both with 18 decimals.
    uint160 internal constant SQRT_PRICE_3000 = 4339505179874779672736325173248;
    /// @dev Roughly 1,000 ETH and 3,000,000 tokens of full-range liquidity.
    uint128 internal constant LIQUIDITY = 54_772e18;

    uint256 internal constant BASE_FEE_PER_GAS = 0.01 gwei;

    MevAwareFeeHook internal hook;
    PoolKey internal poolKey;
    PoolId internal poolId;

    function defaultConfig() internal pure virtual returns (MevAwareFeeHook.Config memory) {
        return MevAwareFeeHook.Config({
            baseFee: 500, // 0.05%
            feePerTick: 100, // +0.01% per tick (1 bp) of per-block σ
            maxFee: 10_000, // 1%
            ewmaWeight: 125_000, // 1/8
            taxThreshold: 0.001 gwei,
            taxMultiplier: 1_000_000
        });
    }

    function setUp() public virtual {
        vm.deal(address(this), 1e30);
        deployFreshManagerAndRouters();
        currency1 = deployMintAndApproveCurrency();
        currency0 = CurrencyLibrary.ADDRESS_ZERO;

        hook = deployHook(defaultConfig(), 0);
        (poolKey, poolId) = createPool(hook, LIQUIDITY);

        vm.fee(BASE_FEE_PER_GAS);
        vm.txGasPrice(BASE_FEE_PER_GAS);
    }

    /// @dev Deploys the hook at an address whose low bits are exactly `HOOK_FLAGS`. `salt` selects
    ///      different high bits so a test can deploy several hooks.
    function deployHook(MevAwareFeeHook.Config memory config, uint160 salt)
        internal
        returns (MevAwareFeeHook h)
    {
        address target = address((uint160(0x4444) + salt) << 144 | HOOK_FLAGS);
        deployCodeTo("MevAwareFeeHook.sol:MevAwareFeeHook", abi.encode(manager, config), target);
        h = MevAwareFeeHook(target);
    }

    function createPool(MevAwareFeeHook h, uint128 liquidity) internal returns (PoolKey memory k, PoolId id) {
        return createPool(h, liquidity, TICK_SPACING);
    }

    /// @dev `tickSpacing` must divide 887220 (the full-range bounds); 10 and 60 do.
    function createPool(MevAwareFeeHook h, uint128 liquidity, int24 tickSpacing)
        internal
        returns (PoolKey memory k, PoolId id)
    {
        k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, tickSpacing, IHooks(address(h)));
        id = k.toId();
        manager.initialize(k, SQRT_PRICE_3000);
        if (liquidity > 0) addLiquidity(k, liquidity);
    }

    function addLiquidity(PoolKey memory k, uint128 liquidity) internal {
        modifyLiquidityRouter.modifyLiquidity{value: uint256(liquidity) / 50 + 1 ether}(
            k,
            ModifyLiquidityParams(FULL_RANGE_LOWER, FULL_RANGE_UPPER, int256(uint256(liquidity)), 0),
            ZERO_BYTES
        );
    }

    /// @dev Swaps through the test router with an unlimited price limit and enough ETH attached for any
    ///      exact-output swap; the router refunds what is left.
    function doSwap(PoolKey memory k, bool zeroForOne, int256 amountSpecified)
        internal
        returns (BalanceDelta)
    {
        uint160 limit = zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT;
        return doSwapTo(k, zeroForOne, amountSpecified, limit);
    }

    function doSwapTo(PoolKey memory k, bool zeroForOne, int256 amountSpecified, uint160 limit)
        internal
        returns (BalanceDelta)
    {
        uint256 value = zeroForOne ? address(this).balance / 2 : 0;
        return swapRouter.swap{value: value}(
            k,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: amountSpecified, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    /// @dev The LP fee of the last `Swap` event the PoolManager emitted, from `vm.recordLogs`.
    function lastSwapFee() internal view returns (uint24 fee) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 swapTopic = IPoolManager.Swap.selector;
        for (uint256 i = logs.length; i > 0; i--) {
            if (logs[i - 1].topics[0] == swapTopic && logs[i - 1].emitter == address(manager)) {
                (,,,,, fee) = abi.decode(logs[i - 1].data, (int128, int128, uint160, uint128, int24, uint24));
                return fee;
            }
        }
        revert("no Swap event");
    }

    function setPriorityFee(uint256 priorityFeePerGas) internal {
        vm.txGasPrice(block.basefee + priorityFeePerGas);
    }

    function currentTick(PoolId id) internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(id);
    }

    function feeGrowth0(PoolId id) internal view returns (uint256 growth) {
        (growth,) = manager.getFeeGrowthGlobals(id);
    }
}
