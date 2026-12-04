// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

import {FeeMath} from "../src/libraries/FeeMath.sol";

contract FeeMathTest is Test {
    uint256 internal constant MAX_ELAPSED = type(uint40).max;

    // -------------------------------------------------------------------------------------------
    // updateVariance
    // -------------------------------------------------------------------------------------------

    function test_updateVariance_examples() public pure {
        // 10-tick move in one block, weight 1/8: sample = 100 × 1e6, estimate = 12.5 × 1e6
        assertEq(FeeMath.updateVariance(0, 0, 10, 1, 125_000), 12_500_000);
        // The same move spread over 4 blocks counts a quarter as much.
        assertEq(FeeMath.updateVariance(0, 0, 10, 4, 125_000), 3_125_000);
        // Direction does not matter.
        assertEq(FeeMath.updateVariance(0, 10, 0, 1, 125_000), 12_500_000);
        // No move decays the estimate by (1 − weight).
        assertEq(FeeMath.updateVariance(8_000_000, 5, 5, 1, 125_000), 7_000_000);
        // Full weight replaces the estimate with the sample.
        assertEq(FeeMath.updateVariance(123, -3, 4, 1, 1_000_000), 49_000_000);
    }

    /// The estimate is a weighted average: it lies between the old estimate and the new sample.
    function testFuzz_updateVariance_staysBetweenEstimateAndSample(
        uint96 variance,
        int24 fromTick,
        int24 toTick,
        uint256 elapsed,
        uint24 weight
    ) public pure {
        variance = uint96(bound(variance, 0, _maxSample()));
        fromTick = int24(bound(fromTick, TickMath.MIN_TICK, TickMath.MAX_TICK));
        toTick = int24(bound(toTick, TickMath.MIN_TICK, TickMath.MAX_TICK));
        elapsed = bound(elapsed, 1, MAX_ELAPSED);
        weight = uint24(bound(weight, 1, 1e6));

        uint256 move = uint256(
            int256(toTick) - int256(fromTick) >= 0
                ? int256(toTick) - int256(fromTick)
                : int256(fromTick) - int256(toTick)
        );
        uint256 sample = move * move * 1e6 / elapsed;
        uint96 updated = FeeMath.updateVariance(variance, fromTick, toTick, elapsed, weight);

        uint256 lo = variance < sample ? variance : sample;
        uint256 hi = variance < sample ? sample : variance;
        assertGe(uint256(updated) + 1, lo); // +1: one division at the end may round below an exact sample
        assertLe(updated, hi + 1);
    }

    /// No input can overflow the uint96 the estimate is stored in.
    function test_updateVariance_extremesFit() public pure {
        uint96 v = FeeMath.updateVariance(type(uint96).max, TickMath.MIN_TICK, TickMath.MAX_TICK, 1, 1);
        assertLe(v, type(uint96).max);
        v = FeeMath.updateVariance(uint96(_maxSample()), TickMath.MIN_TICK, TickMath.MAX_TICK, 1, 1e6);
        assertEq(v, _maxSample());
        v = FeeMath.updateVariance(0, TickMath.MIN_TICK, TickMath.MAX_TICK, MAX_ELAPSED, 1e6);
        assertGt(v, 0);
    }

    function _maxSample() private pure returns (uint256) {
        uint256 range = uint256(int256(TickMath.MAX_TICK) - int256(TickMath.MIN_TICK));
        return range * range * 1e6;
    }

    // -------------------------------------------------------------------------------------------
    // lpFee
    // -------------------------------------------------------------------------------------------

    function test_lpFee_examples() public pure {
        // σ = 5 ticks (variance 25 × 1e6): 500 + 100 × 5
        assertEq(FeeMath.lpFee(25e6, 500, 100, 10_000), 1000);
        // Sub-tick precision: σ = 0.5 ticks
        assertEq(FeeMath.lpFee(250_000, 500, 100, 10_000), 550);
        assertEq(FeeMath.lpFee(0, 500, 100, 10_000), 500);
        assertEq(FeeMath.lpFee(type(uint96).max, 500, 100, 10_000), 10_000);
    }

    function testFuzz_lpFee_boundedAndMonotonic(uint96 a, uint96 b, uint24 base, uint24 perTick, uint24 max)
        public
        pure
    {
        max = uint24(bound(max, 0, 1_000_000));
        base = uint24(bound(base, 0, max));
        (uint96 lo, uint96 hi) = a < b ? (a, b) : (b, a);

        uint24 feeLo = FeeMath.lpFee(lo, base, perTick, max);
        uint24 feeHi = FeeMath.lpFee(hi, base, perTick, max);
        assertGe(feeLo, base);
        assertLe(feeHi, max);
        assertLe(feeLo, feeHi);
    }

    function testFuzz_sigma_isSquareRoot(uint96 variance) public pure {
        uint256 s = FeeMath.sigma(variance);
        uint256 scaled = uint256(variance) * 1e6;
        assertLe(s * s, scaled);
        assertGt((s + 1) * (s + 1), scaled);
    }

    // -------------------------------------------------------------------------------------------
    // mevTax
    // -------------------------------------------------------------------------------------------

    function test_mevTax_examples() public pure {
        assertEq(FeeMath.mevTax(0, 0, 1e6), 0);
        assertEq(FeeMath.mevTax(1 gwei, 1 gwei, 1e6), 0);
        assertEq(FeeMath.mevTax(1 gwei + 1, 1 gwei, 1e6), 1e6);
        assertEq(FeeMath.mevTax(3 gwei, 1 gwei, 1e6), 2e15);
        assertEq(FeeMath.mevTax(3 gwei, 0, 0), 0);
    }

    function testFuzz_mevTax_linearAboveThreshold(uint64 priority, uint64 threshold, uint64 multiplier)
        public
        pure
    {
        uint256 tax = FeeMath.mevTax(priority, threshold, multiplier);
        if (priority <= threshold) assertEq(tax, 0);
        else assertEq(tax, (uint256(priority) - threshold) * multiplier);
    }
}
