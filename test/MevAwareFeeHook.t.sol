// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {CustomRevert} from "v4-core/src/libraries/CustomRevert.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {MevAwareFeeHook} from "../src/MevAwareFeeHook.sol";
import {FeeMath} from "../src/libraries/FeeMath.sol";
import {HookTest} from "./utils/HookTest.sol";

contract MevAwareFeeHookTest is HookTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant PRIORITY = 0.5 gwei;
    uint256 internal TAX; // set in setUp from the config

    event MevTax(PoolId indexed poolId, address indexed sender, uint256 priorityFeePerGas, uint256 tax);

    function setUp() public override {
        super.setUp();
        TAX = (PRIORITY - defaultConfig().taxThreshold) * defaultConfig().taxMultiplier;
    }

    // -------------------------------------------------------------------------------------------
    // Deployment and pool initialization
    // -------------------------------------------------------------------------------------------

    function test_constructor_storesConfig() public view {
        MevAwareFeeHook.Config memory c = defaultConfig();
        assertEq(address(hook.poolManager()), address(manager));
        assertEq(hook.baseFee(), c.baseFee);
        assertEq(hook.feePerTick(), c.feePerTick);
        assertEq(hook.maxFee(), c.maxFee);
        assertEq(hook.ewmaWeight(), c.ewmaWeight);
        assertEq(hook.taxThreshold(), c.taxThreshold);
        assertEq(hook.taxMultiplier(), c.taxMultiplier);
    }

    function test_constructor_revertsAtAddressWithoutFlags() public {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.assume(uint160(predicted) & Hooks.ALL_HOOK_MASK != HOOK_FLAGS);
        vm.expectRevert(abi.encodeWithSelector(Hooks.HookAddressNotValid.selector, predicted));
        new MevAwareFeeHook(manager, defaultConfig());
    }

    function test_constructor_revertsOnInvalidConfig() public {
        MevAwareFeeHook.Config memory c = defaultConfig();
        c.baseFee = c.maxFee + 1;
        _expectInvalidConfig(c);

        c = defaultConfig();
        c.maxFee = uint24(LPFeeLibrary.MAX_LP_FEE + 1);
        _expectInvalidConfig(c);

        c = defaultConfig();
        c.ewmaWeight = 0;
        _expectInvalidConfig(c);

        c = defaultConfig();
        c.ewmaWeight = 1_000_001;
        _expectInvalidConfig(c);
    }

    function _expectInvalidConfig(MevAwareFeeHook.Config memory c) private {
        vm.expectRevert(MevAwareFeeHook.InvalidConfig.selector);
        new MevAwareFeeHook(manager, c);
    }

    function test_initialize_recordsObservation() public view {
        (int24 tick, uint40 blockNumber, uint96 variance, uint96 priorVariance) = hook.observations(poolId);
        assertEq(tick, currentTick(poolId));
        assertEq(blockNumber, block.number);
        assertEq(variance, 0);
        assertEq(priorVariance, 0);
    }

    function test_initialize_revertsForStaticFee() public {
        PoolKey memory k = PoolKey(currency0, currency1, 3000, TICK_SPACING, IHooks(address(hook)));
        vm.expectRevert(
            _wrappedHookError(
                address(hook), IHooks.afterInitialize.selector, MevAwareFeeHook.PoolMustUseDynamicFee.selector
            )
        );
        manager.initialize(k, SQRT_PRICE_3000);
    }

    function test_initialize_revertsForErc20Currency0() public {
        Currency other = deployMintAndApproveCurrency();
        (Currency c0, Currency c1) =
            Currency.unwrap(other) < Currency.unwrap(currency1) ? (other, currency1) : (currency1, other);
        PoolKey memory k = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, TICK_SPACING, IHooks(address(hook)));
        vm.expectRevert(
            _wrappedHookError(
                address(hook),
                IHooks.afterInitialize.selector,
                MevAwareFeeHook.PoolMustUseNativeCurrency0.selector
            )
        );
        manager.initialize(k, SQRT_PRICE_1_1);
    }

    function _wrappedHookError(address target, bytes4 selector, bytes4 inner)
        private
        pure
        returns (bytes memory)
    {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            target,
            selector,
            abi.encodeWithSelector(inner),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    // -------------------------------------------------------------------------------------------
    // Access control
    // -------------------------------------------------------------------------------------------

    function test_callbacks_onlyPoolManager() public {
        SwapParams memory params = SwapParams(true, -1 ether, MIN_PRICE_LIMIT);
        vm.expectRevert(MevAwareFeeHook.NotPoolManager.selector);
        hook.beforeSwap(address(this), poolKey, params, "");

        vm.expectRevert(MevAwareFeeHook.NotPoolManager.selector);
        hook.afterSwap(address(this), poolKey, params, BalanceDelta.wrap(0), "");

        vm.expectRevert(MevAwareFeeHook.NotPoolManager.selector);
        hook.afterInitialize(address(this), poolKey, SQRT_PRICE_3000, 0);
    }

    function test_unusedCallbacks_revert() public {
        vm.expectRevert(MevAwareFeeHook.HookNotImplemented.selector);
        hook.beforeInitialize(address(this), poolKey, SQRT_PRICE_3000);
        vm.expectRevert(MevAwareFeeHook.HookNotImplemented.selector);
        hook.beforeDonate(address(this), poolKey, 1, 1, "");
        vm.expectRevert(MevAwareFeeHook.HookNotImplemented.selector);
        hook.afterDonate(address(this), poolKey, 1, 1, "");
    }

    // -------------------------------------------------------------------------------------------
    // MEV tax
    // -------------------------------------------------------------------------------------------

    function test_tax_zeroAtOrBelowThreshold() public {
        setPriorityFee(defaultConfig().taxThreshold);
        uint256 growthBefore = feeGrowth0(poolId);
        BalanceDelta d = doSwap(poolKey, false, -3000 ether); // token1 in, ETH out: LP fee is in token1
        assertEq(feeGrowth0(poolId), growthBefore, "ETH fee growth changed");
        assertGt(d.amount0(), 0);
        assertEq(hook.previewTax(defaultConfig().taxThreshold), 0);
    }

    function test_tax_previewMatchesFormula() public view {
        assertEq(hook.previewTax(PRIORITY), TAX);
        assertEq(hook.previewTax(0), 0);
    }

    /// Exact input of token1 (ETH is the unspecified output): the swap is unchanged and the swapper
    /// receives exactly `tax` less ETH.
    function test_tax_exactInputOneForZero() public {
        _assertTaxedLikeUntaxed(false, -3000 ether);
    }

    /// Exact output of token1 (ETH is the unspecified input): the swapper pays exactly `tax` more ETH.
    function test_tax_exactOutputZeroForOne() public {
        _assertTaxedLikeUntaxed(true, 3000 ether);
    }

    function _assertTaxedLikeUntaxed(bool zeroForOne, int256 amount) private {
        uint256 snap = vm.snapshotState();
        BalanceDelta plain = doSwap(poolKey, zeroForOne, amount);
        uint256 plainGrowth = feeGrowth0(poolId);
        vm.revertToState(snap);

        setPriorityFee(PRIORITY);
        vm.expectEmit(address(hook));
        emit MevTax(poolId, address(swapRouter), PRIORITY, TAX);
        BalanceDelta taxed = doSwap(poolKey, zeroForOne, amount);

        assertEq(taxed.amount1(), plain.amount1(), "token1 leg changed");
        assertEq(int256(taxed.amount0()), int256(plain.amount0()) - int256(TAX), "ETH leg not reduced by tax");
        assertEq(feeGrowth0(poolId) - plainGrowth, _growthOf(TAX), "tax not donated to LPs");
        assertEq(address(hook).balance, 0);
    }

    /// Exact input of ETH: the tax comes out of the input, so the pool swaps `amountIn − tax`.
    function test_tax_exactInputZeroForOne() public {
        uint256 amountIn = 1 ether;
        uint256 snap = vm.snapshotState();
        BalanceDelta reference_ = doSwap(poolKey, true, -int256(amountIn - TAX));
        vm.revertToState(snap);

        setPriorityFee(PRIORITY);
        uint256 growthBefore = feeGrowth0(poolId);
        BalanceDelta taxed = doSwap(poolKey, true, -int256(amountIn));

        assertEq(taxed.amount0(), -int128(int256(amountIn)), "swapper paid more than amountIn");
        assertEq(taxed.amount1(), reference_.amount1(), "swapped amount is not amountIn - tax");
        // ETH fee growth = tax + the LP fee on (amountIn - tax)
        uint256 lpFee = FullMath.mulDivRoundingUp(amountIn - TAX, hook.baseFee(), 1e6);
        assertApproxEqAbs(feeGrowth0(poolId) - growthBefore, _growthOf(TAX + lpFee), _growthOf(2));
    }

    /// Exact output of ETH: the pool swaps out `amountOut + tax` and the swapper still receives `amountOut`.
    function test_tax_exactOutputOneForZero() public {
        uint256 amountOut = 1 ether;
        uint256 snap = vm.snapshotState();
        BalanceDelta reference_ = doSwap(poolKey, false, int256(amountOut + TAX));
        vm.revertToState(snap);

        setPriorityFee(PRIORITY);
        uint256 growthBefore = feeGrowth0(poolId);
        BalanceDelta taxed = doSwap(poolKey, false, int256(amountOut));

        assertEq(taxed.amount0(), int128(int256(amountOut)), "swapper did not get amountOut");
        assertEq(taxed.amount1(), reference_.amount1(), "swapper did not pay for amountOut + tax");
        assertEq(feeGrowth0(poolId) - growthBefore, _growthOf(TAX));
    }

    function test_tax_revertsWhenItExceedsEthInput() public {
        setPriorityFee(PRIORITY);
        bytes memory inner = abi.encodeWithSelector(MevAwareFeeHook.TaxExceedsInput.selector, TAX, TAX);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeSwap.selector,
                inner,
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        doSwap(poolKey, true, -int256(TAX));
    }

    function test_tax_skippedWithoutInRangeLiquidity() public {
        (PoolKey memory empty, PoolId emptyId) = createPool(deployHook(defaultConfig(), 1), 0);
        setPriorityFee(PRIORITY);
        vm.recordLogs();
        doSwapTo(empty, false, -1 ether, SQRT_PRICE_3000 + 1e20);
        assertEq(feeGrowth0(emptyId), 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != MevTax.selector, "MevTax emitted");
        }
    }

    function test_tax_scalesWithPriorityFee() public {
        setPriorityFee(PRIORITY);
        uint256 g0 = feeGrowth0(poolId);
        doSwap(poolKey, false, -3000 ether);
        uint256 g1 = feeGrowth0(poolId);
        setPriorityFee(2 * PRIORITY);
        doSwap(poolKey, false, -3000 ether);
        uint256 g2 = feeGrowth0(poolId);
        uint256 tax2 = hook.previewTax(2 * PRIORITY);
        assertEq(g1 - g0, _growthOf(TAX));
        assertEq(g2 - g1, _growthOf(tax2));
        assertGt(tax2, 2 * TAX - 1); // threshold makes it slightly more than double
    }

    /// The tax is paid to the LPs in range: withdrawing the position returns exactly `tax` more ETH than
    /// the same history without the tax.
    function test_tax_isCollectedByLiquidityProvider() public {
        uint256 snap = vm.snapshotState();
        doSwap(poolKey, false, -3000 ether);
        uint256 plain = _withdrawAll();
        vm.revertToState(snap);

        setPriorityFee(PRIORITY);
        doSwap(poolKey, false, -3000 ether);
        uint256 taxed = _withdrawAll();

        assertApproxEqAbs(taxed, plain + TAX, 1, "LP did not receive the tax");
        assertEq(address(hook).balance, 0);
    }

    function _withdrawAll() private returns (uint256 ethReceived) {
        uint256 before = address(this).balance;
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams(FULL_RANGE_LOWER, FULL_RANGE_UPPER, -int256(uint256(LIQUIDITY)), 0),
            ZERO_BYTES
        );
        return address(this).balance - before;
    }

    // -------------------------------------------------------------------------------------------
    // Volatility-scaled LP fee
    // -------------------------------------------------------------------------------------------

    function test_fee_isBaseFeeInCalmMarket() public {
        vm.recordLogs();
        doSwap(poolKey, false, -3000 ether);
        assertEq(lastSwapFee(), hook.baseFee());
    }

    /// Only the price right after the first swap of a block is sampled; later swaps in the block (retail
    /// noise, sandwiches) do not enter the estimate.
    function test_fee_observesFirstSwapOfBlockOnly() public {
        vm.roll(block.number + 1);
        doSwap(poolKey, true, -2 ether);
        int24 afterFirst = currentTick(poolId);
        (int24 tick1, uint40 block1, uint96 variance1,) = hook.observations(poolId);
        assertEq(tick1, afterFirst);
        assertEq(block1, block.number);
        assertGt(variance1, 0);

        doSwap(poolKey, false, -60_000 ether);
        assertTrue(currentTick(poolId) != afterFirst);
        (int24 tick2, uint40 block2, uint96 variance2,) = hook.observations(poolId);
        assertEq(tick2, tick1);
        assertEq(block2, block1);
        assertEq(variance2, variance1);
    }

    /// A swap at the block of initialization is not an observation: there is no elapsed block.
    function test_fee_noObservationInInitBlock() public {
        doSwap(poolKey, true, -5 ether);
        (,, uint96 variance,) = hook.observations(poolId);
        assertEq(variance, 0);
    }

    function test_fee_risesAfterVolatileBlocks() public {
        uint24 previous = hook.previewFee(poolId);
        vm.roll(block.number + 1);
        for (uint256 i; i < 5; i++) {
            doSwap(poolKey, i % 2 == 0, i % 2 == 0 ? -2 ether : -6000 ether); // about ±40 ticks
            vm.roll(block.number + 1);
            uint24 fee = hook.previewFee(poolId);
            assertGt(fee, previous, "fee did not rise");
            previous = fee;
        }
        vm.recordLogs();
        doSwap(poolKey, false, -1 ether);
        assertEq(lastSwapFee(), previous, "charged fee differs from preview");
    }

    function test_fee_decaysWhenCalm() public {
        vm.roll(block.number + 1);
        doSwap(poolKey, true, -5 ether); // about -100 ticks, recorded after the swap
        vm.roll(block.number + 1);
        uint24 high = hook.previewFee(poolId);
        assertGt(high, hook.baseFee());

        uint24 previous = high;
        for (uint256 i; i < 40; i++) {
            vm.roll(block.number + 1);
            doSwap(poolKey, false, -1 ether); // tiny swaps: the price barely moves
            uint24 fee = hook.previewFee(poolId);
            assertLe(fee, previous);
            previous = fee;
        }
        assertLt(previous, high / 3, "fee did not decay");
    }

    function test_fee_idleBlocksDiluteAMove() public {
        // The same 100-tick move counts as far less volatile when it took 100 blocks.
        uint256 snap = vm.snapshotState();
        vm.roll(block.number + 1);
        doSwap(poolKey, true, -5 ether);
        vm.roll(block.number + 1);
        uint24 fast = hook.previewFee(poolId);
        vm.revertToState(snap);

        vm.roll(block.number + 100);
        doSwap(poolKey, true, -5 ether);
        vm.roll(block.number + 1);
        uint24 slow = hook.previewFee(poolId);
        assertGt(fast, slow);
    }

    function test_fee_cappedAtMaxFee() public {
        vm.roll(block.number + 1);
        doSwap(poolKey, true, -900 ether); // a huge crash
        vm.roll(block.number + 1);
        assertEq(hook.previewFee(poolId), hook.maxFee());
        vm.recordLogs();
        doSwap(poolKey, false, -1 ether);
        assertEq(lastSwapFee(), hook.maxFee());
    }

    /// A sandwich inside one block cannot raise the fee its victim pays: every swap in a block pays the fee
    /// of the estimate as it stood when the block began, even though the front-run is observed.
    function test_fee_sandwichDoesNotChangeVictimFee() public {
        vm.roll(block.number + 1);
        doSwap(poolKey, true, -2 ether); // some history so the fee is above the base fee
        vm.roll(block.number + 1);
        vm.recordLogs();
        doSwap(poolKey, true, -100 ether); // front-run
        uint24 frontRunFee = lastSwapFee();
        doSwap(poolKey, true, -1 ether); // victim
        assertEq(lastSwapFee(), frontRunFee);
        doSwap(poolKey, false, -250_000 ether); // back-run
        assertEq(lastSwapFee(), frontRunFee);
        assertGt(frontRunFee, hook.baseFee());

        vm.roll(block.number + 1);
        assertGt(hook.previewFee(poolId), frontRunFee, "front-run move not observed for the next block");
    }

    function test_fee_poolsAreIndependent() public {
        (PoolKey memory other, PoolId otherId) = createPool(hook, LIQUIDITY, 10);
        vm.roll(block.number + 1);
        doSwap(other, true, -5 ether);
        vm.roll(block.number + 1);
        assertGt(hook.previewFee(otherId), hook.baseFee());
        assertEq(hook.previewFee(poolId), hook.baseFee());
    }

    function test_volatility_matchesFeeMath() public {
        vm.roll(block.number + 1);
        doSwap(poolKey, true, -5 ether);
        (,, uint96 variance,) = hook.observations(poolId);
        assertEq(hook.volatility(poolId), FeeMath.sigma(variance));
        assertGt(variance, 0);
    }

    // -------------------------------------------------------------------------------------------
    // Fuzz
    // -------------------------------------------------------------------------------------------

    /// Whatever the swap and priority fee, the hook ends with no balance, the fee stays within bounds and
    /// matches the preview, and the LPs receive exactly the previewed tax.
    function testFuzz_swap(bool zeroForOne, bool exactInput, uint256 amount, uint256 priority, uint8 blocks)
        public
    {
        vm.roll(block.number + bound(blocks, 0, 20));
        amount = zeroForOne == exactInput
            ? bound(amount, 0.01 ether, 300 ether)
            : bound(amount, 30 ether, 900_000 ether);
        priority = bound(priority, 0, 5 gwei);
        setPriorityFee(priority);

        uint256 tax = hook.previewTax(priority);
        uint24 expectedFee = hook.previewFee(poolId);
        if (zeroForOne && exactInput && tax >= amount) return; // reverts by design, covered above

        uint256 growthBefore = feeGrowth0(poolId);
        vm.recordLogs();
        BalanceDelta d = doSwap(poolKey, zeroForOne, exactInput ? -int256(amount) : int256(amount));
        uint24 fee = lastSwapFee();

        assertEq(fee, expectedFee, "fee != preview");
        assertGe(fee, hook.baseFee());
        assertLe(fee, hook.maxFee());
        assertEq(address(hook).balance, 0, "hook kept ETH");

        uint256 growth = feeGrowth0(poolId) - growthBefore;
        if (zeroForOne) {
            assertGe(growth, _growthOf(tax), "tax not donated");
        } else {
            assertEq(growth, _growthOf(tax), "tax not donated");
        }
        if (exactInput) assertEq(zeroForOne ? -d.amount0() : -d.amount1(), int128(int256(amount)));
        else assertEq(zeroForOne ? d.amount1() : d.amount0(), int128(int256(amount)));
    }

    // -------------------------------------------------------------------------------------------

    function _growthOf(uint256 amount0) private view returns (uint256) {
        return FullMath.mulDiv(amount0, FixedPoint128.Q128, manager.getLiquidity(poolId));
    }
}
