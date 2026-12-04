# Contributing

Thanks for your interest in improving `mev-aware-fees`.

## Ground rules

- **Security first.** Any change to `src/` must keep every test passing, including the fork
  tests, and must come with tests for the new behaviour. If it changes a property listed in
  [docs/security.md](docs/security.md), update that document too.
- **Show the economics.** A change to the fee or tax logic should come with simulation results
  (`FOUNDRY_PROFILE=sim forge test -vv`) and an updated [docs/simulation.md](docs/simulation.md).
- **Explain suppressed warnings.** A `forge-lint` or Slither suppression needs a comment saying why
  the finding does not apply.

## Before opening a pull request

```console
$ forge fmt
$ forge build --force    # must compile without warnings
$ forge lint
$ forge test
$ ETH_RPC_URL=<rpc url> forge test --match-path "test/fork/*"
$ FOUNDRY_PROFILE=sim forge test -vv
```

If you change gas-sensitive code, run `forge test --match-contract Gas --isolate` and include the
updated `snapshots/` file.

## Reporting vulnerabilities

Please do not open a public issue for a security problem. Contact the maintainer privately first.
