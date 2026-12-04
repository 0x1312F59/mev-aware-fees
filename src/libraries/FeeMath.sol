// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";

/// @title FeeMath
/// @notice Pure math behind `MevAwareFeeHook`: the volatility estimate, the LP fee and the MEV tax.
/// @dev Units:
///      - ticks: one tick is a 0.01% price move, so tick differences are log-price moves in basis points;
///      - variance: squared ticks per block, scaled by `VARIANCE_SCALE` so small values keep precision;
///      - fees: pips (hundredths of a basis point), as in Uniswap v4, where 1_000_000 is 100%.
library FeeMath {
    /// @notice Fixed-point scale of the stored variance (ticks² per block × 1e6).
    uint256 internal constant VARIANCE_SCALE = 1e6;
    /// @notice Denominator of `ewmaWeight` (pips).
    uint256 internal constant WEIGHT_SCALE = 1e6;

    /// @notice Folds the price move between two observations into the exponentially weighted
    ///         moving average of the per-block variance.
    /// @dev The move is divided by the number of blocks it spans, so a quiet pool that trades once every
    ///      100 blocks is not mistaken for a volatile one. The result never exceeds the larger of the old
    ///      variance and the new sample, and the largest possible sample (a move across the whole tick
    ///      range in one block) is about 3.1e18, so it always fits in a uint96.
    /// @param variance The current estimate, in ticks² per block × 1e6.
    /// @param fromTick The pool tick at the previous observation.
    /// @param toTick The pool tick now.
    /// @param elapsedBlocks Blocks since the previous observation; must be non-zero.
    /// @param weight Weight of the new sample, in pips (1..1_000_000).
    function updateVariance(
        uint96 variance,
        int24 fromTick,
        int24 toTick,
        uint256 elapsedBlocks,
        uint24 weight
    ) internal pure returns (uint96) {
        int256 diff = int256(toTick) - int256(fromTick);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 move = uint256(diff >= 0 ? diff : -diff); // non-negative and at most 2 × 887272
        // (variance × (1 − w) + sample × w) with sample = move² × 1e6 / elapsedBlocks, divided once at the
        // end. elapsedBlocks fits in a uint40, so no product comes near 2^256.
        uint256 updated =
            (uint256(variance)
                    * (WEIGHT_SCALE - weight)
                    * elapsedBlocks
                    + move
                    * move
                    * VARIANCE_SCALE
                    * weight) / (WEIGHT_SCALE * elapsedBlocks);
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint96(updated); // bounded by max(variance, sample), see above
    }

    /// @notice The LP fee for a given variance: `baseFee + feePerTick × σ`, capped at `maxFee`.
    /// @param variance The variance estimate, in ticks² per block × 1e6.
    /// @param baseFee Fee in a perfectly calm market, in pips.
    /// @param feePerTick Extra fee per tick of per-block standard deviation, in pips.
    /// @param maxFee Upper bound, in pips.
    function lpFee(uint96 variance, uint24 baseFee, uint24 feePerTick, uint24 maxFee)
        internal
        pure
        returns (uint24)
    {
        uint256 fee = uint256(baseFee) + uint256(feePerTick) * sigma(variance) / 1e6;
        // forge-lint: disable-next-line(unsafe-typecast)
        return fee > maxFee ? maxFee : uint24(fee);
    }

    /// @notice The standard deviation for a variance estimate, in ticks per block × 1e6.
    /// @dev sqrt(σ² × 1e6 × 1e6) = σ × 1e6, so the fee keeps sub-tick precision.
    function sigma(uint96 variance) internal pure returns (uint256) {
        return FixedPointMathLib.sqrt(uint256(variance) * VARIANCE_SCALE);
    }

    /// @notice The MEV tax for a transaction's priority fee: `multiplier × (priorityFee − threshold)`.
    /// @param priorityFeePerGas The effective priority fee of the transaction, `tx.gasprice − block.basefee`.
    /// @param threshold Priority fee per gas that is never taxed, so ordinary users pay nothing.
    /// @param multiplier Tax per unit of taxed priority fee, in gas units.
    /// @return The tax in wei.
    function mevTax(uint256 priorityFeePerGas, uint256 threshold, uint256 multiplier)
        internal
        pure
        returns (uint256)
    {
        if (priorityFeePerGas <= threshold) return 0;
        return (priorityFeePerGas - threshold) * multiplier;
    }
}
