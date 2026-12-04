// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";
import {wadExp} from "solmate/src/utils/SignedWadMath.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";

import {MevAwareFeeHook} from "../../src/MevAwareFeeHook.sol";
import {HookTest} from "../utils/HookTest.sol";

/// @notice Agent-based simulation of LP outcomes on a priority-ordered chain.
///
///         Three pools with identical full-range liquidity see the same external price path and the same
///         retail order flow:
///           - a static 0.05% pool,
///           - a static 0.30% pool,
///           - a pool with `MevAwareFeeHook` (0.05% base fee, volatility surcharge, MEV tax).
///
///         Every block the external price takes a log-normal step, then an arbitrageur trades each pool to
///         the edge of its no-arbitrage band and retail traders send random swaps. Arbitrageurs compete
///         for each opportunity with priority fees, as on OP Stack chains: the winner bids until it keeps
///         only `SEARCHER_KEEP` of the profit. On the static pools the bid goes to the sequencer; on the
///         hooked pool most of it becomes the MEV tax and goes to the LPs.
///
///         Run with `forge test --match-contract Simulation -vv` to print the results.
contract LpOutcomeSimulation is HookTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant BLOCKS = 1500;
    uint256 internal constant ARB_GAS = 150_000; // gas of an arbitrage transaction
    uint256 internal constant SEARCHER_KEEP = 0.1e18; // share of the profit competition leaves the winner
    uint256 internal constant START_PRICE = 3000e18;

    struct Venue {
        string name;
        PoolKey key;
        PoolId id;
        MevAwareFeeHook hook; // zero for the static pools
        uint256 arbTrades;
        uint256 lpTax; // wei donated to LPs by the hook
        uint256 sequencer; // wei paid as priority fees by arbitrageurs
        int256 searcher; // net profit of arbitrageurs, in wei
        int256 arbMarkout; // value LPs gained from arbitrage trades at the external price (negative: LVR)
        int256 retailMarkout; // value LPs gained from retail trades at the external price
        uint256 retailFees; // LP fees paid by retail, in wei
        uint256 retailNotional; // retail volume, in wei
    }

    Venue[] internal venues;
    uint256 internal price; // external price, token1 per ETH, 18 decimals

    function setUp() public override {
        super.setUp(); // creates the hooked pool with LIQUIDITY
        PoolKey memory low = _staticPool(500, 10);
        PoolKey memory high = _staticPool(3000, 60);
        venues.push(_venue("static 0.05%", low, MevAwareFeeHook(address(0))));
        venues.push(_venue("static 0.30%", high, MevAwareFeeHook(address(0))));
        venues.push(_venue("MevAwareFeeHook", poolKey, hook));

        // Ablations: each half of the hook on its own.
        MevAwareFeeHook.Config memory taxOnly = defaultConfig();
        taxOnly.feePerTick = 0;
        MevAwareFeeHook.Config memory feeOnly = defaultConfig();
        feeOnly.taxMultiplier = 0;
        MevAwareFeeHook taxHook = deployHook(taxOnly, 1);
        MevAwareFeeHook feeHook = deployHook(feeOnly, 2);
        (PoolKey memory taxKey,) = createPool(taxHook, LIQUIDITY);
        (PoolKey memory feeKey,) = createPool(feeHook, LIQUIDITY);
        venues.push(_venue("  ablation: MEV tax only", taxKey, taxHook));
        venues.push(_venue("  ablation: volatility fee only", feeKey, feeHook));
        price = START_PRICE;
    }

    function _staticPool(uint24 fee, int24 spacing) private returns (PoolKey memory k) {
        k = PoolKey(currency0, currency1, fee, spacing, IHooks(address(0)));
        manager.initialize(k, SQRT_PRICE_3000);
        addLiquidity(k, LIQUIDITY);
    }

    function _venue(string memory name, PoolKey memory k, MevAwareFeeHook h)
        private
        pure
        returns (Venue memory v)
    {
        v.name = name;
        v.key = k;
        v.id = k.toId();
        v.hook = h;
    }

    function _fee(Venue storage v) private view returns (uint256) {
        return address(v.hook) == address(0) ? v.key.fee : v.hook.previewFee(v.id);
    }

    // -------------------------------------------------------------------------------------------

    /// Calm, then volatile, then calm again, with retail flow.
    function test_simulation_regimeSwitchWithRetail() public {
        _run(1, true);
    }

    /// The same price path without retail flow: what is left is pure loss-versus-rebalancing.
    function test_simulation_arbitrageOnly() public {
        _run(1, false);
    }

    function test_simulation_otherSeed() public {
        _run(2, true);
    }

    function _run(uint256 seed, bool retail) private {
        for (uint256 b; b < BLOCKS; b++) {
            vm.roll(block.number + 1);
            vm.warp(block.timestamp + 2);
            _movePrice(seed, b);
            for (uint256 i; i < venues.length; i++) {
                _arbitrage(venues[i]);
            }
            if (retail) _retail(seed, b);
            if ((b + 1) % (BLOCKS / 3) == 0) {
                console2.log(
                    "block %d: true sigma %d ticks, estimated (milli-ticks): %d",
                    b + 1,
                    b < 2 * BLOCKS / 3 && b >= BLOCKS / 3 ? 15 : 3,
                    hook.volatility(venues[2].id) / 1e3
                );
            }
        }

        console2.log("final price (token per ETH):", price / 1e18);
        for (uint256 i; i < venues.length; i++) {
            _report(venues[i]);
        }
        // Arbitrage is the toxic flow: the hooked pool must lose less to it than either static pool.
        assertGt(venues[2].arbMarkout, venues[0].arbMarkout, "hook lost more to arbitrage than static 0.05%");
        assertGt(venues[2].arbMarkout, venues[1].arbMarkout, "hook lost more to arbitrage than static 0.30%");
    }

    // -------------------------------------------------------------------------------------------
    // Agents
    // -------------------------------------------------------------------------------------------

    /// @dev Log-normal step with per-block σ of 3 ticks, rising to 15 ticks in the middle third.
    function _movePrice(uint256 seed, uint256 b) private {
        int256 sigma = (b >= BLOCKS / 3 && b < 2 * BLOCKS / 3) ? int256(0.0015e18) : int256(0.0003e18);
        int256 z = _normal(keccak256(abi.encode(seed, "price", b)));
        price = uint256(int256(price) * wadExp(sigma * z / 1e18 - sigma * sigma / 2e18) / 1e18);
    }

    function _arbitrage(Venue storage v) private {
        uint256 fee = _fee(v);
        (uint160 sqrtP,,,) = manager.getSlot0(v.id);
        uint256 poolPrice = FullMath.mulDiv(uint256(sqrtP) * 1e9, uint256(sqrtP) * 1e9, 1 << 192);

        // Trade until the marginal price including the fee equals the external price.
        bool zeroForOne;
        uint256 target;
        if (poolPrice * (1e6 - fee) > price * 1e6) {
            zeroForOne = true; // pool overprices ETH: sell ETH into it
            target = price * 1e6 / (1e6 - fee);
        } else if (poolPrice * 1e6 < price * (1e6 - fee)) {
            target = price * (1e6 - fee) / 1e6; // pool underprices ETH: buy it
        } else {
            return;
        }
        uint160 limit = _sqrtPriceX96(target);

        // Value of the opportunity, measured by trading at zero priority fee and rolling back.
        vm.txGasPrice(block.basefee);
        uint256 snap = vm.snapshotState();
        int256 gross = _value(doSwapTo(v.key, zeroForOne, -1e30, limit));
        vm.revertToStateAndDelete(snap);
        int256 net = gross - int256(ARB_GAS * block.basefee);
        if (net <= 0) return;

        // Competitive bidding: the winner pays all but SEARCHER_KEEP of the profit in priority fee + tax.
        uint256 budget = uint256(net) * (1e18 - SEARCHER_KEEP) / 1e18;
        uint256 bid = budget / ARB_GAS;
        if (address(v.hook) != address(0) && v.hook.taxMultiplier() > 0) {
            uint256 m = v.hook.taxMultiplier();
            uint256 t = v.hook.taxThreshold();
            uint256 taxedBid = (budget + m * t) / (ARB_GAS + m);
            if (taxedBid > t) bid = taxedBid;
        }
        setPriorityFee(bid);

        uint256 tax = address(v.hook) == address(0) ? 0 : v.hook.previewTax(bid);
        int256 realized = _value(doSwapTo(v.key, zeroForOne, -1e30, limit));
        vm.txGasPrice(block.basefee);

        v.arbTrades++;
        v.lpTax += tax;
        v.sequencer += bid * ARB_GAS;
        v.searcher += realized - int256((block.basefee + bid) * ARB_GAS);
        v.arbMarkout -= realized; // includes the tax, which the LPs receive
    }

    /// @dev One retail swap per block with probability 1/2, 0.05 to 1 ETH of notional, random direction.
    ///      Retail volume is the same in every pool whatever its fee: see docs/simulation.md.
    function _retail(uint256 seed, uint256 b) private {
        uint256 r = uint256(keccak256(abi.encode(seed, "retail", b)));
        if (r % 2 == 0) return;
        uint256 notional = 0.05 ether + (r >> 8) % 0.95 ether;
        bool sellEth = (r >> 128) % 2 == 0;
        vm.txGasPrice(block.basefee); // no priority fee: below the tax threshold
        for (uint256 i; i < venues.length; i++) {
            Venue storage v = venues[i];
            uint256 fee = _fee(v);
            BalanceDelta d = sellEth
                ? doSwap(v.key, true, -int256(notional))
                : doSwap(v.key, false, -int256(notional * price / 1e18));
            v.retailMarkout -= _value(d);
            v.retailFees += notional * fee / 1e6;
            v.retailNotional += notional;
        }
    }

    // -------------------------------------------------------------------------------------------
    // Accounting
    // -------------------------------------------------------------------------------------------

    /// @dev Values in milli-ETH. The LP markout (arbitrage + retail) is the LP's result against a portfolio
    ///      that rebalances at the external price: fees and tax earned minus loss-versus-rebalancing.
    function _report(Venue storage v) private {
        console2.log("--", v.name);
        console2.log("   LP markout, total:", (v.arbMarkout + v.retailMarkout) / 1e15);
        console2.log("     from arbitrage (LVR net of fees and tax):", v.arbMarkout / 1e15);
        console2.log("     from retail:", v.retailMarkout / 1e15);
        console2.log("   arbitrage trades:", v.arbTrades);
        console2.log("   MEV tax to LPs:", v.lpTax / 1e15);
        console2.log("   priority fees to sequencer:", v.sequencer / 1e15);
        console2.log("   searcher profit:", v.searcher / 1e15);
        if (v.retailNotional > 0) {
            console2.log("   average retail fee (pips):", v.retailFees * 1e6 / v.retailNotional);
        }
        _assertLiquidityWithdrawable(v);
    }

    /// @dev Sanity check of the pool's books: the position can still be withdrawn in full.
    function _assertLiquidityWithdrawable(Venue storage v) private {
        uint256 eth = address(this).balance;
        modifyLiquidityRouter.modifyLiquidity(
            v.key,
            ModifyLiquidityParams(FULL_RANGE_LOWER, FULL_RANGE_UPPER, -int256(uint256(LIQUIDITY)), 0),
            ZERO_BYTES
        );
        assertGt(address(this).balance, eth);
        assertEq(manager.getLiquidity(v.id), 0);
    }

    /// @dev Value of a swap to the swapper, in wei at the external price.
    function _value(BalanceDelta d) private view returns (int256) {
        return int256(d.amount0()) + int256(d.amount1()) * 1e18 / int256(price);
    }

    function _sqrtPriceX96(uint256 p) private pure returns (uint160) {
        // sqrt(p / 1e18) × 2^96 = sqrt(p × 1e18) × 2^96 / 1e18
        return uint160(FullMath.mulDiv(FixedPointMathLib.sqrt(p * 1e18), 1 << 96, 1e18));
    }

    /// @dev Approximately standard normal (Irwin–Hall with 12 uniforms), as a WAD.
    function _normal(bytes32 h) private pure returns (int256 z) {
        for (uint256 i; i < 12; i++) {
            z += int256(uint256(keccak256(abi.encode(h, i))) % 1e18);
        }
        z -= 6e18;
    }
}
