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

After the upgrade, quote and execute on the same mainnet operator proxy. Run `forge build` to generate the [keeper ABI](src/interfaces/IRedemptionOperatorKeeper.sol). Anyone can read quotes. Check `operator.approvedCallers(signerAddress)` once at startup.

With ethers v5, start with `checker()` once per block. Set `gasPrice` to the expected effective fee in wei, including the tip. All sizes use 18 decimals, including USDC-funded routes.

```js
const { Contract, utils } = require("ethers")
const { abi } = require("./out/IRedemptionOperatorKeeper.sol/IRedemptionOperatorKeeper.json")
const operator = new Contract("0x3F7C15d053Ab332D194D0040815E466d34387E40", abi, provider)
const wad = utils.parseEther

const quote = await operator.checker({ gasPrice })
// Adaptive search between custom bounds
// const quote = await operator.checkerForRange(wad("5000"), wad("80000"), { gasPrice })
// Exact sizes, up to 16 per call
// const quote = await operator.checkerForSizes([wad("5000"), wad("12500")], { gasPrice })
```

All three reads share the same profit and gas policy. Use `eth_call` for discovery and estimate gas only for execution. Log `quote.state` and `quote.incomplete` separately. A partial search can still return a usable quote.

- **Send** `quote.execPayload` unchanged to `operator.address` from the approved signer only when `quote.canExec` is true. Keep `maxFeePerGas` at or below `quote.maxGasPrice` and refresh stale quotes.
- **Alert** on `NotConfigured` (1), `SearchFailed` (3), `EthPriceUnavailable` (5) or `GasPriceNotSet` (6). Log and retry failed RPC calls.
- **Skip** when there is no opportunity, profit is below the minimum or gas exceeds the cap.

A default `checker()` read can use about 20M gas, above the 16,777,216 gas limit for a single transaction (EIP-7825). Reth and Geth allow `eth_call` above that limit, up to their 50M default cap. If your provider applies the transaction limit to reads, split the default range across `checkerForRange` calls, such as 5,000–40,000 and 40,000–320,000. Each half used at most 15.2M gas in mainnet replays. Split a size list that exceeds the limit across `checkerForSizes` calls.

Make split reads with the same `blockTag` and `gasPrice`. Simulate each ready payload from the approved signer at that block. Compare the returned crvUSD profits and send only one payload. A successful execution invalidates the other quotes.

## Security

### Audits

- yAudit
- Chain Security

## License

MIT License

## Documentation

For detailed protocol documentation, visit [docs.resupply.fi](https://docs.resupply.fi)
