# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project adheres to
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.1.0] - 2026-12-04

### Added

- `MevAwareFeeHook`: Uniswap v4 hook with an MEV tax on priority fees, donated to in-range LPs,
  and a volatility-scaled dynamic LP fee observed once per block.
- `FeeMath`: variance update, LP fee and tax math.
- Unit, fuzz, invariant and mainnet fork tests; an agent-based LP outcome simulation with
  ablations; gas snapshots; deployment script with CREATE2 salt mining.
