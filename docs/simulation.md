# LP outcome simulation

[`test/simulation/LpOutcome.t.sol`](../test/simulation/LpOutcome.t.sol) compares what liquidity
providers earn in a pool with `MevAwareFeeHook` and in static-fee pools under identical
conditions. It runs on a real Uniswap v4 PoolManager, so every trade goes through the actual
swap math, fee accounting and hook calls.

```console
$ FOUNDRY_PROFILE=sim forge test -vv
```

## Model

**Pools.** Five ETH/token pools, each with the same full-range liquidity (L = 54,772e18: about
1,000 ETH and 3,000,000 tokens at the starting price of 3,000):

| Pool | Fee | Hook |
|---|---|---|
| Static 0.05% | 0.05% | none |
| Static 0.30% | 0.30% | none |
| MevAwareFeeHook | 0.05% base, +0.01% per tick of σ, cap 1% | tax multiplier 1,000,000, threshold 0.001 gwei |
| Ablation: MEV tax only | 0.05% | as above, `feePerTick = 0` |
| Ablation: volatility fee only | as above | `taxMultiplier = 0` |

**Market.** 1,500 blocks of 2 seconds. The external price follows a log-normal random walk
with per-block σ of 0.03% (3 ticks) in the first and last third and 0.15% (15 ticks) in the
middle third. The base fee is 0.01 gwei.

**Arbitrage.** Each block, before any other trade (priority ordering), an arbitrageur trades
each pool until the marginal price including the LP fee equals the external price. It first
measures the opportunity by executing the trade at zero priority fee and rolling it back. If
the profit exceeds the gas cost (150,000 gas at the base fee), searchers compete for it: the
winner pays 90% of the net profit as priority fee plus tax and keeps 10%. With priority fee
`p`, gas `G`, tax multiplier `m` and threshold `θ`, the winning bid solves
`p × G + m × (p − θ) = 0.9 × profit`.

**Retail.** With probability 1/2 per block, a retail trader sends one swap of 0.05 to 1 ETH of
notional in a random direction, at zero priority fee (so no tax). The same trade is sent to
every pool.

**Metric.** The LP markout: the value the LPs gain from each trade, measured at the external
price at that moment. Summed over all trades it equals the LPs' result against a portfolio
that holds the same assets and rebalances at the market price, that is, fees and tax earned
minus LVR. This is the standard way to measure LP performance; comparing with buy-and-hold
would mostly measure where the price happened to end.

## Arbitrage only

Without retail flow, everything the LPs lose goes to arbitrage. Milli-ETH over 1,500 blocks:

| Pool | LP markout | Arbitrage trades | MEV tax to LPs | Priority fees to sequencer | Searcher profit |
|---|---:|---:|---:|---:|---:|
| Static 0.05% | −202 | 623 | 0 | 181 | 20 |
| Static 0.30% | −84 | 219 | 0 | 75 | 8 |
| **MevAwareFeeHook** | **−25** | 404 | 91 | 13 | 11 |
| Ablation: MEV tax only | −44 | 623 | 157 | 23 | 20 |
| Ablation: volatility fee only | −116 | 404 | 0 | 104 | 11 |

The books balance: in every pool, the LPs' loss before tax equals what the sequencer, the
searcher and (through the tax) the LPs themselves receive. For the hooked pool,
116 = 91 + 13 + 11 (with rounding), which is also the loss of the volatility-fee-only pool:
the tax does not change how much arbitrage happens, only who is paid for it.

- **The tax is the bigger lever.** With the fee unchanged at 0.05%, it cuts the LP loss from
  202 to 44 (78%). That is the share the formula predicts: competition bids away 90% of the
  profit, and the LPs receive `m / (G + m) = 87%` of the bid.
- **The volatility fee shrinks the opportunity.** With higher fees in the volatile phase, there
  are fewer and smaller arbitrage trades (404 instead of 623).
- **They combine.** The full hook loses 25: 88% less than the static 0.05% pool and 70% less
  than the static 0.30% pool.

The volatility estimate tracks the true σ (ticks per block, at the end of each phase):

| Block | True σ | Estimated σ |
|---:|---:|---:|
| 500 | 3 | 2.5 |
| 1,000 | 15 | 12.6 |
| 1,500 | 3 | 2.8 |

It reads slightly low because arbitrage moves the pool only to the edge of the no-arbitrage
band, not all the way to the market price.

## With retail flow

Same price path, with retail trades. Milli-ETH:

| Pool | LP markout | From arbitrage | From retail | Average retail fee |
|---|---:|---:|---:|---:|
| Static 0.05% | 104 | −372 | 476 | 0.050% |
| Static 0.30% | 1,343 | −135 | 1,479 | 0.300% |
| **MevAwareFeeHook** | **848** | **−44** | 893 | 0.154% |
| Ablation: MEV tax only | 394 | −82 | 476 | 0.050% |
| Ablation: volatility fee only | 690 | −202 | 893 | 0.154% |

A second seed gives the same ordering (hook −41 from arbitrage against −350 and −126).

The hook still loses the least to arbitrage by a wide margin. In total, though, the static
0.30% pool comes out ahead, and the reason is a simplification in the model: **retail volume is
the same in every pool regardless of its fee.** Retail traders in the 0.30% pool pay twice the
hooked pool's average fee and six times the 0.05% pool's, and in reality aggregators would
route them to the cheaper pools. The retail column therefore overstates the advantage of high
fees, and the arbitrage column is the reliable comparison.

The tax-only configuration is the most conservative choice for a real deployment: retail pays
exactly what it pays in a 0.05% pool, and the LPs keep 78% of what they would otherwise lose to
arbitrage.

### The estimator and retail noise

With retail flow, the volatility estimate in the calm phases is two to three times the true σ
(6.0 and 8.7 ticks instead of 3). In blocks where the price stays within the no-arbitrage band,
nobody arbitrages, so the first swap of the block is a retail trade and its price impact is
recorded as a price move. This is why the hooked pool's average retail fee is 0.154% rather
than closer to its 0.05% base.

An earlier version sampled the price before the first swap of each block instead of after it,
which always captured the previous block's retail trades. With the second seed it charged
retail 0.167% on average, against 0.152% for the current version. Possible further steps, not
implemented:

- sample only swaps that paid a priority fee above the threshold, which retail never does,
  with a fallback so the estimate cannot go stale in a pool without arbitrage;
- a lower `feePerTick` for pairs with heavy retail flow relative to liquidity.

## Caveats

- Full-range liquidity only. Concentrated positions change the size of each arbitrage, not who
  is paid for it.
- One arbitrageur per pool and block, with a fixed 10% margin. More aggressive competition
  raises both the sequencer's and the LPs' share; a monopolist searcher bids nothing and the tax
  captures nothing.
- Gas costs, the fee schedule and the price process are stylised. The figures show the
  mechanism, not a forecast for a specific pool.
