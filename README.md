# mev-aware-fees

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Solidity](https://img.shields.io/badge/solidity-0.8.26-363636.svg)](foundry.toml)
[![Uniswap v4](https://img.shields.io/badge/Uniswap-v4%20hook-FF007A.svg)](https://docs.uniswap.org/contracts/v4/overview)
[![Built with Foundry](https://img.shields.io/badge/built%20with-Foundry-FFDB1C.svg)](https://getfoundry.sh)

A Uniswap v4 hook that makes arbitrageurs pay liquidity providers for the value they
extract. On chains that order transactions by priority fee, it turns most of what searchers
bid for an arbitrage into LP income, and it raises the swap fee when the market is volatile.

In a simulation with identical liquidity, price path and order flow, LPs in the hooked pool
lost **88% less to arbitrage** than in a static 0.05% pool and **70% less** than in a static
0.30% pool ([details](#results)).

```text
 searcher (priority fee p)            PoolManager                 MevAwareFeeHook
   │  swap                                │                              │
   │─────────────────────────────────────▶│  beforeSwap ────────────────▶│ tax = m × (p − threshold)
   │                                      │◀── donate(tax) to LPs ───────│ fee = base + k × σ
   │                                      │◀── delta: swapper owes tax ──│
   │                                      │  swap at fee                 │
   │                                      │  afterSwap ─────────────────▶│ first swap of the block:
   │◀──── output, minus the tax ──────────│                              │ record tick, update σ
```

## Background

Liquidity providers in an AMM lose money to arbitrage. When the market price moves, the pool
still quotes the old price until an arbitrageur trades it back, and the LPs are on the losing
side of that trade. This cost is called loss-versus-rebalancing (LVR,
[Milionis et al., 2022](https://arxiv.org/abs/2208.06046)); it grows with the square of
volatility and is the main reason passive liquidity provision often loses money.

Swap fees offset part of it, but a static fee is a blunt tool: too low and arbitrageurs keep
most of the value, too high and ordinary traders go elsewhere.

On rollups that order transactions by priority fee (OP Stack chains such as Base and
Optimism, and Unichain), searchers compete for each arbitrage by bidding priority fees, and
competition pushes the bid close to the full value of the opportunity. Today that value goes
to the sequencer. [Robinson and White (2024)](https://www.paradigm.xyz/2024/06/priority-is-all-you-need)
observed that an application can capture it with an **MEV tax**: charge each transaction a
multiple of its priority fee. Searchers still compete, and the winner still bids up to the
opportunity's value, but now most of the bid goes to the application.

This hook applies that idea to an AMM, and pairs it with a fee that tracks volatility.

## How it works

**MEV tax.** Every swap pays `taxMultiplier × (priority fee − taxThreshold)` wei of ETH, which
the hook donates to the in-range LPs before the swap runs. Ordinary users, whose priority fee
is at or below the threshold, pay nothing. A searcher bidding priority fee `p` with a
transaction of `G` gas pays `p × G` to the sequencer and about `p × m` to the LPs, so the LPs
receive a share `m / (G + m)` of every competitive bid: 87% with `m = 1,000,000` and
`G = 150,000`.

**Volatility-scaled LP fee.** Right after the first swap of each block, the hook records the
pool tick and folds the move since the previous record into an exponentially weighted moving
average of the per-block variance. Every swap in the next block pays
`baseFee + feePerTick × σ`, capped at `maxFee`. On a priority-ordered chain the first swap of
a block is the arbitrage that realigns the pool with the market, so the records sample the
market price rather than the noise of uninformed trades.

Design choices worth knowing:

- **One fee per block.** All swaps in a block pay the fee computed when the block began, so a
  front-run cannot raise the fee its victim pays.
- **Moves are normalised by elapsed blocks.** A 100-tick move over 100 quiet blocks is not
  mistaken for a 100-tick move in one block.
- **No owner.** Configuration is immutable and there is no admin, pause or upgrade path.
- **The hook never holds funds.** The tax is taken from the swapper and donated in the same
  call.
- **Pools must use native ETH as `currency0`**, because the tax is denominated in wei, and a
  dynamic fee.

## Results

`test/simulation/LpOutcome.t.sol` runs an agent-based simulation on a real PoolManager. Five
pools with identical full-range liquidity (about 1,000 ETH and 3,000,000 tokens) see the same
1,500-block price path: per-block σ of 3 ticks, then 15 ticks, then 3 ticks again. Each block,
an arbitrageur trades each pool to the edge of its no-arbitrage band, bidding 90% of its profit
in priority fees and tax. The full model and its caveats are in
[docs/simulation.md](docs/simulation.md).

Arbitrage only, which isolates LVR (milli-ETH over 1,500 blocks):

| Pool | LP loss to arbitrage | MEV tax to LPs | Priority fees to sequencer | Searcher profit |
|---|---:|---:|---:|---:|
| Static 0.05% | −202 | 0 | 181 | 20 |
| Static 0.30% | −84 | 0 | 75 | 8 |
| **MevAwareFeeHook** | **−25** | 91 | 13 | 11 |
| Ablation: MEV tax only | −44 | 157 | 23 | 20 |
| Ablation: volatility fee only | −116 | 0 | 104 | 11 |

The MEV tax alone recovers 78% of the arbitrage value (87% of the 90% that competition bids
away) while keeping the fee at 0.05%. The volatility fee helps on its own and combines well
with the tax: higher fees shrink the arbitrage, and the tax captures most of what is left.

With retail flow added, the static 0.30% pool earns the most in total, because the simulation
holds retail volume fixed and retail there pays twice the hooked pool's average fee. Real
traders route to the cheapest pool, so that number flatters high static fees. See
[docs/simulation.md](docs/simulation.md#with-retail-flow) for the table and discussion.

## Getting started

Requires [Foundry](https://getfoundry.sh).

```console
$ git clone --recurse-submodules https://github.com/0x1312F59/mev-aware-fees
$ cd mev-aware-fees
$ forge build
$ forge test
```

The simulation takes about a minute and prints its results with `-vv`:

```console
$ FOUNDRY_PROFILE=sim forge test -vv
```

Fork tests deploy the hook through the deterministic deployment proxy against the live
Uniswap v4 PoolManager on Ethereum and trade through it. They need an RPC URL (any recent
state; no archive node) and are skipped otherwise:

```console
$ ETH_RPC_URL=http://127.0.0.1:8545 forge test --match-path "test/fork/*"
```

## Contracts

| Contract | Purpose |
|---|---|
| [`MevAwareFeeHook`](src/MevAwareFeeHook.sol) | The hook: MEV tax in `beforeSwap`, volatility observation in `afterSwap`, fee override |
| [`FeeMath`](src/libraries/FeeMath.sol) | Pure math: variance update, LP fee, MEV tax |
| [`HookMiner`](script/HookMiner.sol) | Finds a CREATE2 salt for an address that encodes the hook's permissions |
| [`Deploy`](script/Deploy.s.sol) | Deployment script |

### Configuration

| Parameter | Example | Meaning |
|---|---|---|
| `baseFee` | 500 (0.05%) | LP fee in a perfectly calm market, in pips |
| `feePerTick` | 100 (0.01%) | Extra LP fee per tick of per-block σ |
| `maxFee` | 10,000 (1%) | Upper bound of the LP fee |
| `ewmaWeight` | 125,000 (1/8) | Weight of each new variance sample |
| `taxThreshold` | 0.001 gwei | Priority fee per gas that is never taxed |
| `taxMultiplier` | 1,000,000 | Tax per wei of taxed priority fee, in gas units |

How to choose them for a given chain and pair: [docs/parameters.md](docs/parameters.md).

### For integrators

- `previewFee(poolId)` returns the LP fee every swap pays for the rest of the current block.
- `previewTax(priorityFeePerGas)` returns the tax in wei.
- The tax depends on `tx.gasprice`. Quote with the gas price you will send: an `eth_call` with
  no gas price quotes the swap without the tax.
- An exact-input swap of ETH pays the tax out of its input and reverts with `TaxExceedsInput` if
  the tax would consume all of it.

## Testing and security

| Kind | What it covers |
|---|---|
| Unit | Deployment checks, all four swap modes with and without tax, tax delivery to LPs, threshold, no-liquidity case, fee rise and decay, idle-block normalisation, cap, sandwich resistance, independent pools, access control |
| Fuzz | Any swap, priority fee and block gap: fee equals the preview and stays in bounds, the hook keeps nothing, the tax is donated; `FeeMath` bounds, monotonicity and overflow |
| Invariant | Random swaps, priority fees, liquidity changes and block jumps: no funds in the hook, predictable fee, one fee per block, tax reaches LPs, correct observations, all positions withdrawable |
| Fork | Deployment through the CREATE2 proxy at a mined address and trades against the mainnet PoolManager |
| Simulation | LP outcomes against static-fee pools, with ablations |

The suite catches 11 of 12 deliberately injected bugs; the twelfth is behaviourally
equivalent to the original. Slither and `forge lint` report no unexplained findings. The threat
model, attacks considered and known limitations are in [docs/security.md](docs/security.md).

This code has not been audited. Use it at your own risk.

## Gas

Swaps through the v4 test router, each in its own transaction (`forge test --match-contract
Gas --isolate`, results in [`snapshots/`](snapshots)):

| Swap | Gas | Overhead |
|---|---:|---:|
| Static pool without a hook | 120,618 | |
| Hooked pool, later in a block, no tax | 132,977 | +12,359 |
| Hooked pool, first in a block (records the observation) | 138,626 | +18,008 |
| Hooked pool, first in a block, with tax (donation) | 172,466 | +51,848 |

Only searchers that bid above the threshold pay for the donation, and only the first swap of a
block pays for the observation.

## Deployment

```console
$ POOL_MANAGER=<address> forge script script/Deploy.s.sol \
    --rpc-url <network> --account <keystore> --broadcast --verify
```

The script mines a salt so the hook lands at an address that encodes its permissions, then
deploys it through the deterministic deployment proxy. Parameters are read from the
environment (see [docs/parameters.md](docs/parameters.md)). Pools are then created with
`PoolManager.initialize` using native ETH as `currency0`, `LPFeeLibrary.DYNAMIC_FEE_FLAG` as
the fee, and the hook's address.

## Limitations

- The tax only works where priority fees decide ordering and searchers compete in the open. On
  Ethereum mainnet, searchers pay block builders directly and bid no priority fee, so the tax
  captures nothing there (the volatility fee still works).
- The volatility estimate reads retail noise as volatility in blocks without arbitrage, which
  raises the average fee; the simulation quantifies this.
- Just-in-time liquidity added before an arbitrage in the same block shares in that block's tax.

All of these are discussed in [docs/security.md](docs/security.md).

## License

[MIT](LICENSE)
