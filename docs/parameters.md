# Choosing parameters

All parameters are fixed at deployment and shared by every pool that uses the hook instance.
Deploy one hook per configuration. The deployment script reads them from the environment:

| Variable | Parameter | Default |
|---|---|---|
| `BASE_FEE` | `baseFee` | 500 |
| `FEE_PER_TICK` | `feePerTick` | 100 |
| `MAX_FEE` | `maxFee` | 10,000 |
| `EWMA_WEIGHT` | `ewmaWeight` | 125,000 |
| `TAX_THRESHOLD_WEI` | `taxThreshold` | 1,000,000 (0.001 gwei) |
| `TAX_MULTIPLIER` | `taxMultiplier` | 1,000,000 |

Fees are in pips: 1,000,000 is 100%, 100 is one basis point.

## MEV tax

**`taxMultiplier` (m)** sets the LPs' share of a competitive bid. A searcher bidding priority fee
`p` with a transaction of `G` gas pays `p × G` to the sequencer and `m × (p − threshold)` to the
LPs, so the LPs receive roughly `m / (G + m)`:

| m | LP share at G = 150,000 | LP share at G = 400,000 |
|---:|---:|---:|
| 150,000 | 50% | 27% |
| 1,000,000 | 87% | 71% |
| 10,000,000 | 98.5% | 96% |

A larger `m` also makes each unit of priority fee more expensive, so searchers bid lower priority
fees; the total they pay is set by the value of the opportunity, not by `m`. The practical limit
is the tax on swaps that bid a priority fee for reasons other than arbitrage, for example to get
included quickly when blocks are full. With `m = 1,000,000`, each gwei of priority fee above the
threshold costs 0.001 ETH.

**`taxThreshold`** is the priority fee that is never taxed. Set it above what wallets send by
default on the target chain (check recent blocks or the chain's `eth_maxPriorityFeePerGas`), so
ordinary users never pay the tax, and below what searchers bid for meaningful opportunities.
Every searcher bid is reduced by the threshold before taxing, so a high threshold leaves small
arbitrages untaxed.

Set `taxMultiplier = 0` to disable the tax, for example on chains without priority ordering.

## Volatility fee

**`baseFee`** is the fee in a perfectly calm market. Choose it as you would choose a static fee
tier for the pair's quietest periods.

**`feePerTick`** is how much the fee rises per tick (0.01%) of per-block price standard
deviation. LVR per unit of liquidity grows with σ², and the fee that offsets it grows roughly
with σ, which is why the surcharge is linear in σ. With the default of 100, a market moving 5
ticks per block (σ = 0.05%) pays `500 + 100 × 5 = 1,000` pips (0.10%). Lower it for pairs with
heavy retail flow relative to liquidity: retail price impact is partly recorded as volatility
(see [simulation.md](simulation.md#the-estimator-and-retail-noise)).

**`maxFee`** caps the fee in extreme moves, so the pool keeps quoting competitive prices after a
crash. It must not exceed 1,000,000.

**`ewmaWeight`** is the weight of each new observation. With weight `w` the estimate has a memory
of about `1 / w` observed blocks: 125,000 (1/8) reacts within a few blocks and forgets a shock
after about 20 blocks. A larger weight reacts faster but is easier to move with a single trade.
It must be between 1 and 1,000,000.

## Per-block σ in practice

The per-block σ depends on the block time. For an asset with annualised volatility `V` and block
time `t` seconds, σ per block ≈ `V × sqrt(t / 31,536,000)`. At V = 60% and 2-second blocks this is
about 0.015%, or 1.5 ticks, so in normal markets the surcharge is small and it dominates only
during sharp moves.
