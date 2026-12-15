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

After the upgrade, use the same mainnet proxy for quotes and execution. Run `forge build` for the [keeper ABI](src/interfaces/IRedemptionOperatorKeeper.sol). Anyone can read quotes. Check `operator.approvedCallers(signerAddress)` once at startup.

Call `checker()` once per block. In this ethers v5 example, `gasPrice` is the expected effective price in wei, including `tip`.

```js
const { Contract } = require("ethers")
const { abi } = require("./out/IRedemptionOperatorKeeper.sol/IRedemptionOperatorKeeper.json")
const operator = new Contract("0x3F7C15d053Ab332D194D0040815E466d34387E40", abi, provider)

const quote = await operator.checker({ gasPrice })
console.log(quote.state, quote.incomplete, quote.expectedProfit.toString())
if (quote.canExec) {
    await signer.sendTransaction({
        to: operator.address,
        data: quote.execPayload,
        maxFeePerGas: gasPrice,
        maxPriorityFeePerGas: tip
    })
}
```

- Send the payload unchanged. `maxGasPrice` is the fee ceiling. Estimate gas only for execution and refresh stale quotes.
- `incomplete` means at least one preview reverted. Healthy quotes remain usable. Alert on failed reads, `NotConfigured` (1), `SearchFailed` (3), `EthPriceUnavailable` (5) or `GasPriceNotSet` (6).
- `checker()` uses the current 1–9 sizes in `(await operator.keeperConfig()).sizes`. Bots pick up manager changes automatically. Use `operator.checkerForSizes(sizes, { gasPrice })` for 1–16 custom amounts. All sizes use 18 decimals, including USDC-funded routes.
- If your provider limits reads, split the sizes across calls with the same `blockTag` and `gasPrice`. Compare `expectedProfit` (crvUSD before gas, 18 decimals) across ready quotes and send only the best one. A successful execution invalidates the rest.

Before changing the default sizes, simulate the new policy at the target RPC gas limit. Even grids of the same length can have different costs.

## Security

### Audits

- yAudit
- Chain Security

## License

MIT License

## Documentation

For detailed protocol documentation, visit [docs.resupply.fi](https://docs.resupply.fi)
