// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {SafeCast} from "v4-core/src/libraries/SafeCast.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta,
    BeforeSwapDeltaLibrary,
    toBeforeSwapDelta
} from "v4-core/src/types/BeforeSwapDelta.sol";
import {CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {FeeMath} from "./libraries/FeeMath.sol";

/// @title MevAwareFeeHook
/// @notice A Uniswap v4 hook that makes arbitrageurs pay liquidity providers for the value they extract.
///
///         1. **MEV tax.** Every swap pays `taxMultiplier × (priority fee − taxThreshold)` wei of ETH, which
///            is donated to the in-range LPs before the swap executes. On chains that order transactions by
///            priority fee, searchers competing for an opportunity bid their priority fee up to the
///            opportunity's value; the tax turns most of that bid into LP income instead of sequencer
///            income. Ordinary swaps with a priority fee at or below the threshold pay nothing.
///         2. **Volatility-scaled LP fee.** Right after the first swap of each block the hook records the
///            pool tick and folds the move since the previous record into a moving average of the
///            per-block variance. On a priority-ordered chain the first swap of a block is the arbitrage
///            that realigns the pool with the market, so these records sample the market price rather than
///            the noise of uninformed trades. Every swap in a block pays `baseFee + feePerTick × σ`, with σ
///            as it stood when the block began, so LPs charge more exactly when loss-versus-rebalancing
///            (which grows with σ²) is largest.
///
/// @dev The hook has no owner and no mutable configuration. Pools must use a dynamic fee and native ETH as
///      `currency0`, because the tax is denominated in wei. The hook holds no tokens between calls: the
///      tax it takes from the swapper is donated within the same `beforeSwap`.
contract MevAwareFeeHook is IHooks {
    using LPFeeLibrary for uint24;
    using PoolIdLibrary for PoolKey;
    using SafeCast for uint256;
    using StateLibrary for IPoolManager;

    /// @notice Per-pool volatility state, packed into one storage slot.
    /// @param tick Pool tick right after the first swap of the last observed block.
    /// @param blockNumber Last observed block.
    /// @param variance Moving average of the per-block variance, in ticks² per block × 1e6, including the
    ///        last observed block.
    /// @param priorVariance `variance` before the last observed block. Swaps in that block keep paying
    ///        the fee of this value, so the first swap of a block cannot change the fee of the rest.
    struct Observation {
        int24 tick;
        uint40 blockNumber;
        uint96 variance;
        uint96 priorVariance;
    }

    /// @notice Immutable configuration, fixed at deployment.
    /// @param baseFee LP fee in a calm market, in pips (500 = 0.05%).
    /// @param feePerTick Extra LP fee per tick of per-block standard deviation, in pips.
    /// @param maxFee Upper bound of the LP fee, in pips.
    /// @param ewmaWeight Weight of each new variance sample, in pips (125_000 = 1/8).
    /// @param taxThreshold Priority fee per gas that is never taxed, in wei.
    /// @param taxMultiplier Tax per wei of taxed priority fee per gas, in gas units.
    struct Config {
        uint24 baseFee;
        uint24 feePerTick;
        uint24 maxFee;
        uint24 ewmaWeight;
        uint64 taxThreshold;
        uint64 taxMultiplier;
    }

    /// @notice Emitted when a swap pays the MEV tax.
    /// @param poolId The pool whose in-range LPs received the tax.
    /// @param sender The address that called `PoolManager.swap` (usually a router).
    /// @param priorityFeePerGas The transaction's priority fee per gas.
    /// @param tax The tax in wei.
    event MevTax(PoolId indexed poolId, address indexed sender, uint256 priorityFeePerGas, uint256 tax);

    error NotPoolManager();
    error HookNotImplemented();
    error InvalidConfig();
    error PoolMustUseDynamicFee();
    error PoolMustUseNativeCurrency0();
    error TaxExceedsInput(uint256 tax, uint256 amountIn);

    IPoolManager public immutable poolManager;

    uint24 public immutable baseFee;
    uint24 public immutable feePerTick;
    uint24 public immutable maxFee;
    uint24 public immutable ewmaWeight;
    uint256 public immutable taxThreshold;
    uint256 public immutable taxMultiplier;

    mapping(PoolId => Observation) public observations;

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    constructor(IPoolManager _poolManager, Config memory config) {
        if (
            config.maxFee > LPFeeLibrary.MAX_LP_FEE || config.baseFee > config.maxFee
                || config.ewmaWeight == 0 || config.ewmaWeight > FeeMath.WEIGHT_SCALE
        ) revert InvalidConfig();

        poolManager = _poolManager;
        baseFee = config.baseFee;
        feePerTick = config.feePerTick;
        maxFee = config.maxFee;
        ewmaWeight = config.ewmaWeight;
        taxThreshold = config.taxThreshold;
        taxMultiplier = config.taxMultiplier;

        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    /// @notice The hook callbacks this contract implements; its address must encode exactly these.
    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ---------------------------------------------------------------------------------------------
    // Views for routers, searchers and front ends
    // ---------------------------------------------------------------------------------------------

    /// @notice The LP fee of every swap in `poolId` for the rest of the current block.
    function previewFee(PoolId poolId) public view returns (uint24) {
        Observation storage obs = observations[poolId];
        // Equality is intended: it identifies the block whose first swap was already observed.
        // slither-disable-next-line incorrect-equality
        uint96 variance = obs.blockNumber == block.number ? obs.priorVariance : obs.variance;
        return FeeMath.lpFee(variance, baseFee, feePerTick, maxFee);
    }

    /// @notice The MEV tax, in wei, for a swap sent with the given priority fee per gas.
    function previewTax(uint256 priorityFeePerGas) public view returns (uint256) {
        return FeeMath.mevTax(priorityFeePerGas, taxThreshold, taxMultiplier);
    }

    /// @notice The per-block standard deviation of the pool tick, in ticks × 1e6.
    function volatility(PoolId poolId) external view returns (uint256) {
        return FeeMath.sigma(observations[poolId].variance);
    }

    // ---------------------------------------------------------------------------------------------
    // Hook callbacks
    // ---------------------------------------------------------------------------------------------

    /// @inheritdoc IHooks
    function afterInitialize(address, PoolKey calldata key, uint160, int24 tick)
        external
        onlyPoolManager
        returns (bytes4)
    {
        if (!key.fee.isDynamicFee()) revert PoolMustUseDynamicFee();
        if (!CurrencyLibrary.isAddressZero(key.currency0)) revert PoolMustUseNativeCurrency0();

        observations[key.toId()] =
            Observation({tick: tick, blockNumber: _blockNumber(), variance: 0, priorVariance: 0});
        return IHooks.afterInitialize.selector;
    }

    /// @inheritdoc IHooks
    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId poolId = key.toId();
        uint24 fee = previewFee(poolId);
        BeforeSwapDelta delta = _chargeTax(poolId, sender, key, params);
        return (IHooks.beforeSwap.selector, delta, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @inheritdoc IHooks
    /// @dev Records the tick after the first swap of each block. Later swaps in the block change nothing.
    function afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        PoolId poolId = key.toId();
        Observation storage obs = observations[poolId];
        uint256 lastBlock = obs.blockNumber;
        if (block.number > lastBlock) {
            // slither-disable-next-line unused-return
            (, int24 tick,,) = poolManager.getSlot0(poolId);
            uint96 variance = obs.variance;
            obs.priorVariance = variance;
            obs.variance =
                FeeMath.updateVariance(variance, obs.tick, tick, block.number - lastBlock, ewmaWeight);
            obs.tick = tick;
            obs.blockNumber = _blockNumber();
        }
        return (IHooks.afterSwap.selector, 0);
    }

    /// @dev Takes the tax from the swapper in currency0 (ETH) and donates it to the in-range LPs.
    ///      The hook returns a positive delta in currency0, which the PoolManager charges to the swapper,
    ///      and the donation creates an equal negative delta, so the hook's balance nets to zero.
    function _chargeTax(PoolId poolId, address sender, PoolKey calldata key, SwapParams calldata params)
        private
        returns (BeforeSwapDelta)
    {
        uint256 priorityFee = tx.gasprice > block.basefee ? tx.gasprice - block.basefee : 0;
        uint256 tax = FeeMath.mevTax(priorityFee, taxThreshold, taxMultiplier);
        if (tax == 0) return BeforeSwapDeltaLibrary.ZERO_DELTA;

        // A donation needs in-range liquidity. Without it there is no LP at the current price to pay.
        if (poolManager.getLiquidity(poolId) == 0) return BeforeSwapDeltaLibrary.ZERO_DELTA;

        int128 taxDelta = tax.toInt128();
        // currency0 is the specified currency for exact-input zeroForOne and exact-output oneForZero swaps.
        bool currency0Specified = (params.amountSpecified < 0) == params.zeroForOne;
        if (currency0Specified && params.amountSpecified < 0) {
            // Exact input of ETH: the tax comes out of the input and must leave something to swap.
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 amountIn = uint256(-params.amountSpecified); // positive: amountSpecified < 0
            if (tax >= amountIn) revert TaxExceedsInput(tax, amountIn);
        }

        emit MevTax(poolId, sender, priorityFee, tax);
        // The returned delta is (-tax, 0) charged to this hook, settled by the positive delta returned below.
        // slither-disable-next-line unused-return
        // forge-lint: disable-next-line(unused-return)
        poolManager.donate(key, tax, 0, "");

        return currency0Specified ? toBeforeSwapDelta(taxDelta, 0) : toBeforeSwapDelta(0, taxDelta);
    }

    /// @dev 2^40 blocks last more than 3,000 years even at ten blocks per second.
    function _blockNumber() private view returns (uint40) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint40(block.number);
    }

    // ---------------------------------------------------------------------------------------------
    // Callbacks this hook does not use. The PoolManager only calls the ones encoded in the address,
    // so these exist to satisfy the interface and revert if anything else calls them.
    // ---------------------------------------------------------------------------------------------

    function beforeInitialize(address, PoolKey calldata, uint160) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }
}
