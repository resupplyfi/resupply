# Resupply Finance Protocol

## Overview

Resupply is a CDP-based stablecoin protocol that enables users to maximize yield on their stablecoin lending positions.

## Development Setup

### Prerequisites

- [Foundry](https://book.getfoundry.sh/getting-started/installation)

### Build

```shell
forge build
```

### Test

```shell
forge test
```

## Environment Variables

This project uses several environment variables for deployment and configuration. Create a `.env` file in the root directory with the following variables:

| Variable Name               | Usage      | Description                                                                           |
| --------------------------- | ---------- | ------------------------------------------------------------------------------------- |
| `WALLET_TYPE`               | SafeHelper | Tells SafeHelper which type of account to use (options: "local", "ledger", "account") |
| `SAFE_PROPOSER_ACCOUNT`     | SafeHelper | Account name used in SafeHelper when walletType="account"                             |
| `SAFE_PROPOSER_PASSWORD`    | SafeHelper | Password for the safe proposer account (optional, bypasses keystore prompt)           |
| `SAFE_PROPOSER_PRIVATE_KEY` | SafeHelper | Private key used in SafeHelper when walletType="local"                                |
| `KEEPER_OWNER`              | Deployment | Optional owner override for `DeployKeeper`; defaults to `Protocol.DEPLOYER`           |
| `MAINNET_URL`               | Network    | RPC URL for mainnet                                                                   |
| `SOLX_PATH`                 | Network    | Path to solx binary                                                                   |
| `ETHERSCAN_API_KEY`         | Network    | API key for Etherscan verification                                                    |

Deployment scripts that broadcast transactions should use Foundry's native wallet flags:

```shell
forge script script/actions/DeployRouterSwappers.s.sol:DeployRouterSwappers \
  --rpc-url "$MAINNET_URL" \
  --broadcast \
  --account <foundry-keystore-account>
```

## Redemption keeper

This upgrade removes `isProfitable` and `executeRedemption`. Switch bots at the proxy upgrade. Build the [keeper ABI](src/interfaces/IRedemptionOperatorKeeper.sol) with `forge build`. Anyone can quote. Check `operator.approvedCallers(signerAddress)` once at startup.

Call `checker()` once per block and send its payload unchanged to the same mainnet proxy. In ethers v5, pass the expected effective `gasPrice` in wei, including your `tip`.

```js
const { Contract } = require("ethers")
const { abi } = require("./out/IRedemptionOperatorKeeper.sol/IRedemptionOperatorKeeper.json")
const operator = new Contract("0x3F7C15d053Ab332D194D0040815E466d34387E40", abi, provider)

const failures = { 1: "NotConfigured", 3: "SearchFailed", 5: "EthPriceUnavailable", 6: "GasPriceNotSet" }

const quote = await operator.checker({ gasPrice })
if (failures[quote.state]) throw new Error(failures[quote.state])
if (quote.incomplete) console.warn("Some redemption previews failed")
if (quote.canExec) {
    await signer.sendTransaction({
        to: operator.address,
        data: quote.execPayload,
        maxFeePerGas: gasPrice,
        maxPriorityFeePerGas: tip
    })
}
```

- Alert on errors. `incomplete` means some previews failed. A ready quote is still usable.
- Keep `maxFeePerGas` at or below `quote.maxGasPrice`. Estimate gas only for execution. Refresh stale quotes.
- `expectedProfit` is an estimate. Read `profit` from the receipt's `RedemptionExecuted` event for the actual transfer. Both are crvUSD before gas, with 18 decimals.
- `checker()` follows the manager's 1–9 sizes in `(await operator.keeperConfig()).sizes`. To override them for one call, use `operator.checkerForSizes(sizes, { gasPrice })` with 1–16 nonzero amounts, each scaled by `1e18` even for USDC routes.
- For smaller RPC limits, split the grid at the same `blockTag` and `gasPrice`. Send only the ready quote with the highest `expectedProfit`. One successful execution invalidates the others.

Test any new default grid against the target RPC gas limit before calling `setKeeperConfig`.

## Security

### Audits

- yAudit
- Chain Security

## License

MIT License

## Documentation

For detailed protocol documentation, visit [docs.resupply.fi](https://docs.resupply.fi)
