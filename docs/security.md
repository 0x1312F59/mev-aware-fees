# Security

This code has not been audited. This document records the security reasoning behind the
design, how it is tested, and what is deliberately out of scope.

## Trust model

| Party | Trusted for |
|---|---|
| Hook | Has no owner, admin, pause, upgrade path or mutable configuration. Holds no funds between calls. |
| PoolManager | To call the hook as specified by Uniswap v4. All callbacks reject any other caller. |
| Swappers and searchers | Nothing. They can only pay the tax and fee the hook computes. |
| Sequencer | To order transactions by priority fee. If it does not, the tax captures less (see below), but nothing breaks. |
| Pool creators | Nothing. The hook rejects pools without a dynamic fee or without native ETH as `currency0`. |

## Properties and how they are enforced

| Property | Mechanism | Tested by |
|---|---|---|
| The hook never keeps funds | The tax is returned as a hook delta and donated in the same `beforeSwap`, so the hook's balance in the PoolManager nets to zero | `invariant_hookHoldsNothing`, `testFuzz_swap`, all tax unit tests |
| The swapper pays exactly the tax, in all four swap modes | The delta is applied to the specified or unspecified side, whichever is currency0 | `test_tax_exactInput*`, `test_tax_exactOutput*` |
| The tax reaches the in-range LPs | `PoolManager.donate` to the liquidity at the current tick | `test_tax_isCollectedByLiquidityProvider`, `invariant_taxReachesLiquidityProviders`, fork test |
| Ordinary users pay no tax | Priority fees at or below `taxThreshold` are not taxed | `test_tax_zeroAtOrBelowThreshold`, fork test |
| The fee stays within `[baseFee, maxFee]` | Cap in `FeeMath.lpFee`; config checked in the constructor | `invariant_feeWithinBounds`, `testFuzz_lpFee_boundedAndMonotonic` |
| A swap pays exactly the previewed fee, and all swaps in a block pay the same fee | `beforeSwap` uses `previewFee`; in the block of the last observation it uses the variance from before that observation | `invariant_feeIsPredictable`, `test_fee_sandwichDoesNotChangeVictimFee` |
| Only the first swap of a block is observed | `afterSwap` updates only when `block.number` has advanced | `invariant_observationIsFirstSwapOfBlock`, `test_fee_observesFirstSwapOfBlockOnly` |
| The variance cannot overflow | The update is a weighted average of the old value and a sample bounded by the tick range | `testFuzz_updateVariance_staysBetweenEstimateAndSample`, `test_updateVariance_extremesFit` |
| LP positions stay withdrawable | Donations only add to fee growth | `afterInvariant` withdraws every position after each run |

## Attacks and failure modes considered

**Evading the tax by paying the block producer directly.** Where searchers pay builders
through bundles and coinbase transfers (Ethereum mainnet) instead of priority fees, the tax
sees no priority fee and charges nothing. The hook is designed for chains where the sequencer
orders by priority fee and there is no private ordering market: OP Stack chains and Unichain.
On other chains, deploy with `taxMultiplier = 0` to use the volatility fee alone.

**Splitting or batching swaps.** Each swap is taxed on the transaction's priority fee, so a
transaction with several swaps through hooked pools pays the tax for each. This cannot reduce
the tax, only increase it.

**Swapping when there is no in-range liquidity.** A donation needs liquidity at the current
tick, so the hook skips the tax when there is none. A searcher could exploit this only if the
pool's current price sat in a liquidity gap, and moving it there first takes a swap that is
itself taxed. A gap at the current price is rare in a pool with full-range liquidity.

**Just-in-time liquidity.** Liquidity added in the same block, ahead of an arbitrage, receives
its share of that swap's tax, as with any v4 donation. A JIT provider competes with passive LPs
for the tax; it does not reduce what the searcher pays.

**Manipulating the volatility estimate upwards.** To record a large move, an attacker must be
the first swap of a block, which on a priority-ordered chain means outbidding the arbitrageurs
and paying the tax on that bid. The move is then corrected by arbitrage at the attacker's
expense, and each sample has a weight of only `ewmaWeight`. The result is a higher fee, which
benefits LPs.

**Manipulating it downwards.** Hiding real volatility would require the first swap of each block
to put the price back near the previous record, against the arbitrageurs who move it to the
market price, and paying the tax for the top slot every block.

**Sandwiching with the fee.** A front-run cannot change the fee its victim pays: every swap in a
block pays the fee of the variance as it stood before the block's observation.

**Stale estimates.** The estimate only changes when a block has a swap. After a volatile period
followed by inactivity, the next swap still pays the high fee; the move it records is then
divided by the number of idle blocks, so the estimate drops sharply afterwards.

**Retail noise.** In blocks without arbitrage, the first swap is a retail trade and its price
impact is recorded as volatility. The simulation measured the estimate at two to three times the
true σ in calm periods with heavy retail flow ([simulation.md](simulation.md#the-estimator-and-retail-noise)).
This raises fees, which is safe for LPs but costs volume.

**Large taxes on small swaps.** An exact-input ETH swap pays the tax out of its input and reverts
with `TaxExceedsInput` if the tax would consume all of it. For other swap modes the tax is added
to the swapper's debt or subtracted from its ETH output; routers' slippage checks apply as usual.

**Quotes without the tax.** `eth_call` often runs with a gas price of zero, so a simulated swap
pays no tax. Integrators who send priority fees above the threshold must simulate with the gas
price they will use, or add `previewTax`.

**`block.number` on rollups.** OP Stack chains return the L2 block number, as the hook expects.
Arbitrum returns an approximation of the L1 block number and does not order by priority fee, so
it is not a target chain.

**Fixed configuration.** Parameters cannot be changed after deployment. A wrong configuration is
fixed by deploying a new hook and migrating liquidity to new pools.

## Test sensitivity

Each of these deliberately injected bugs was caught by the suite (`forge test`):

| Injected bug | Failing tests |
|---|---|
| Hook keeps the tax instead of donating it | 8: every taxed swap reverts with an unsettled delta (unit tests for all four swap modes, fuzz, gas) |
| Tax delta applied to the wrong side of the swap | 8, the same tests |
| Fee may change within a block | `test_fee_sandwichDoesNotChangeVictimFee`, `invariant_feeIsPredictable` |
| Every swap is observed, not only the first of each block | 14 |
| No in-range liquidity check | `test_tax_skippedWithoutInRangeLiquidity` |
| No access control on callbacks | `test_callbacks_onlyPoolManager` |
| Variance not normalised by elapsed blocks | 5, including `test_fee_idleBlocksDiluteAMove` |
| Fee cap removed | 4, including `invariant_feeWithinBounds` |
| Static-fee pools accepted | `test_initialize_revertsForStaticFee` |
| Tax on the whole gas price instead of the priority fee | 10 |
| `TaxExceedsInput` boundary off by one | `test_tax_revertsWhenItExceedsEthInput` |

Changing the threshold comparison from `<=` to `<` is not caught, because it is equivalent: at a
priority fee equal to the threshold the formula already gives zero.

The invariant campaign makes 256 runs of 64 calls across swaps in all four modes with priority
fees from 0 to 20 gwei, liquidity added and removed around the current price, and block jumps.

## Static analysis

`forge lint` and Slither 0.11.6 (`slither . --filter-paths "lib/|test/|script/"`) report no
findings after these reviewed annotations:

| Finding | Location | Why it is accepted |
|---|---|---|
| Strict equality on `block.number` | `previewFee` | Intended: it identifies the block whose first swap was already observed |
| Unused return of `getSlot0` | `afterSwap` | Only the tick is needed |
| Unused return of `donate` | `_chargeTax` | The donation's delta is known (`-tax` in currency0) and settled by the hook's return delta |
| Truncating casts | `FeeMath`, `_blockNumber`, `_chargeTax` | Each is bounded by construction; the bound is stated next to the cast |

Tests are linted without the `environment-read-across-mutation` rule, which applies only to
via-IR builds; the tests are compiled without via-IR.
