// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {MevAwareFeeHook} from "../../src/MevAwareFeeHook.sol";
import {HookTest} from "../utils/HookTest.sol";

/// @notice Drives the pool with random swaps in all four modes, random priority fees, block jumps and
///         liquidity changes, and records every deviation from the hook's specification in ghost counters.
contract Handler is CommonBase, StdCheats, StdUtils {
    using StateLibrary for IPoolManager;

    IPoolManager internal immutable manager;
    MevAwareFeeHook internal immutable hook;
    PoolSwapTest internal immutable swapRouter;
    PoolModifyLiquidityTest internal immutable liquidityRouter;
    PoolKey internal key;
    PoolId internal immutable id;

    struct Position {
        int24 lower;
        int24 upper;
        uint128 liquidity;
        bytes32 salt;
    }

    Position[] internal positions;

    // Ghosts
    uint256 public swaps;
    uint256 public taxedSwaps;
    uint256 public totalTax;
    uint256 public feeMismatches; // LP fee charged differs from previewFee before the swap
    uint256 public feeOutOfBounds;
    uint256 public taxMismatches; // ETH fee growth increased by less than the tax
    uint256 public observationMismatches; // stored tick is not the tick after the block's first swap
    uint256 public sandwichFeeChanges; // fee changed between swaps of the same block
    uint24 internal lastFeeInBlock;
    uint256 internal lastSwapBlock;

    constructor(
        IPoolManager _manager,
        MevAwareFeeHook _hook,
        PoolSwapTest _swapRouter,
        PoolModifyLiquidityTest _liquidityRouter,
        PoolKey memory _key,
        PoolId _id
    ) {
        manager = _manager;
        hook = _hook;
        swapRouter = _swapRouter;
        liquidityRouter = _liquidityRouter;
        key = _key;
        id = _id;
        MockERC20 token = MockERC20(Currency.unwrap(_key.currency1));
        token.mint(address(this), 1e40);
        token.approve(address(_swapRouter), type(uint256).max);
        token.approve(address(_liquidityRouter), type(uint256).max);
        vm.deal(address(this), 1e30);
    }

    function swap(bool zeroForOne, bool exactInput, uint256 amount, uint256 priority) external {
        priority = bound(priority, 0, 20 gwei);
        vm.txGasPrice(block.basefee + priority);

        // ETH amounts for ETH-specified swaps, token amounts otherwise.
        bool ethSpecified = zeroForOne == exactInput;
        amount = ethSpecified ? bound(amount, 1e9, 50 ether) : bound(amount, 1e12, 150_000 ether);
        uint256 tax = hook.previewTax(priority);
        uint24 expectedFee = hook.previewFee(id);
        bool firstInBlock = _isFirstSwapOfBlock();

        uint256 growthBefore = _feeGrowth0();
        uint128 liquidityBefore = manager.getLiquidity(id);
        vm.recordLogs();
        try swapRouter.swap{value: zeroForOne ? 1000 ether : 0}(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: exactInput ? -int256(amount) : int256(amount),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) returns (
            BalanceDelta
        ) {
            swaps++;
            (uint24 fee, bool taxCharged) = _readLogs();
            if (fee != expectedFee) feeMismatches++;
            if (fee < hook.baseFee() || fee > hook.maxFee()) feeOutOfBounds++;

            if (block.number == lastSwapBlock && fee != lastFeeInBlock) sandwichFeeChanges++;
            lastSwapBlock = block.number;
            lastFeeInBlock = fee;

            // The tax is charged exactly when it is positive and there is in-range liquidity to receive it.
            if (taxCharged != (tax > 0 && liquidityBefore > 0)) taxMismatches++;
            if (taxCharged) {
                taxedSwaps++;
                totalTax += tax;
                // The donation is spread over the liquidity in range before the swap. LP fees on ETH input
                // can only add to the growth.
                if (_feeGrowth0() - growthBefore < FullMath.mulDiv(tax, FixedPoint128.Q128, liquidityBefore))
                {
                    taxMismatches++;
                }
            }
            if (firstInBlock) {
                (, int24 tick,,) = manager.getSlot0(id);
                (int24 recorded,,,) = hook.observations(id);
                if (recorded != tick) observationMismatches++;
            }
        } catch {}
        vm.txGasPrice(block.basefee);
    }

    function addLiquidity(uint256 lowerSeed, uint256 widthSeed, uint256 liquidity) external {
        // Ranges near the current price, so every position holds a non-zero amount of some token.
        (, int24 tick,,) = manager.getSlot0(id);
        int24 lower = (tick / 60 - int24(int256(bound(lowerSeed, 0, 200)))) * 60;
        int24 upper = lower + int24(int256(bound(widthSeed, 1, 300))) * 60;
        uint128 l = uint128(bound(liquidity, 1e18, 1e22));
        bytes32 salt = bytes32(positions.length + 1);
        try liquidityRouter.modifyLiquidity{value: 1_000_000 ether}(
            key, ModifyLiquidityParams(lower, upper, int256(uint256(l)), salt), ""
        ) {
            positions.push(Position(lower, upper, l, salt));
        } catch {}
    }

    function removeLiquidity(uint256 index) external {
        if (positions.length == 0) return;
        index = bound(index, 0, positions.length - 1);
        Position memory p = positions[index];
        liquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams(p.lower, p.upper, -int256(uint256(p.liquidity)), p.salt), ""
        );
        positions[index] = positions[positions.length - 1];
        positions.pop();
    }

    function roll(uint256 blocks) external {
        vm.roll(block.number + bound(blocks, 1, 50));
    }

    function removeAllPositions() external {
        while (positions.length > 0) {
            this.removeLiquidity(0);
        }
    }

    // -------------------------------------------------------------------------------------------

    function _isFirstSwapOfBlock() private view returns (bool) {
        (, uint40 recordedBlock,,) = hook.observations(id);
        return block.number > recordedBlock;
    }

    function _feeGrowth0() private view returns (uint256 g) {
        (g,) = manager.getFeeGrowthGlobals(id);
    }

    /// @dev The LP fee from the PoolManager's `Swap` event, and whether the hook emitted `MevTax`.
    function _readLogs() private view returns (uint24 fee, bool taxCharged) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            bytes32 topic = logs[i].topics[0];
            if (logs[i].emitter == address(hook) && topic == MevAwareFeeHook.MevTax.selector) {
                taxCharged = true;
            } else if (logs[i].emitter == address(manager) && topic == IPoolManager.Swap.selector) {
                (,,,,, fee) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
            }
        }
    }

    receive() external payable {}
}

contract HookInvariantTest is HookTest {
    Handler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new Handler(manager, hook, swapRouter, modifyLiquidityRouter, poolKey, poolId);
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = Handler.swap.selector;
        selectors[1] = Handler.addLiquidity.selector;
        selectors[2] = Handler.removeLiquidity.selector;
        selectors[3] = Handler.roll.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
    }

    /// The hook never keeps tokens or PoolManager credit: the tax is donated in the same call.
    function invariant_hookHoldsNothing() public view {
        assertEq(address(hook).balance, 0);
        assertEq(currency1.balanceOf(address(hook)), 0);
        assertEq(manager.balanceOf(address(hook), currency0.toId()), 0);
        assertEq(manager.balanceOf(address(hook), currency1.toId()), 0);
    }

    function invariant_feeWithinBounds() public view {
        uint24 fee = hook.previewFee(poolId);
        assertGe(fee, hook.baseFee());
        assertLe(fee, hook.maxFee());
        assertEq(handler.feeOutOfBounds(), 0);
    }

    /// Every swap pays exactly the fee previewed before it, and all swaps of a block pay the same fee.
    function invariant_feeIsPredictable() public view {
        assertEq(handler.feeMismatches(), 0);
        assertEq(handler.sandwichFeeChanges(), 0);
    }

    function invariant_taxReachesLiquidityProviders() public view {
        assertEq(handler.taxMismatches(), 0);
    }

    function invariant_observationIsFirstSwapOfBlock() public view {
        assertEq(handler.observationMismatches(), 0);
        (, uint40 recordedBlock, uint96 variance, uint96 prior) = hook.observations(poolId);
        assertLe(recordedBlock, block.number);
        uint256 range = uint256(int256(TickMath.MAX_TICK) - int256(TickMath.MIN_TICK));
        assertLe(variance, range * range * 1e6);
        assertLe(prior, range * range * 1e6);
    }

    /// After any history, every position can still be withdrawn: the donations never broke the books.
    function afterInvariant() public {
        handler.removeAllPositions();
        assertEq(address(hook).balance, 0);
    }
}
