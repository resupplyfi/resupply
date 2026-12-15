// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Keeper-facing ABI for redemption discovery and execution.
/// @dev Keeper integration:
/// 1. At startup, confirm `approvedCallers(signer)` on the operator.
/// 2. Each block, `eth_call` `checker()` with `gasPrice` (or `maxFeePerGas`) set to the fee the
///    transaction would pay, at least the next block's base fee. Leave `from` unset, because clients
///    check the sender's balance against that price. Without a gas price, clients simulate a zero base
///    fee, so `checker` returns `GasPriceNotSet`. Leave the gas limit at the client's cap (50M by
///    default); with too little gas the call reverts with "out of gas" rather than search partially.
/// 3. When `canExec` is true, send `execPayload` unchanged to the operator, with `maxFeePerGas` no
///    higher than `maxGasPrice`. Estimate the gas limit: `KeeperConfig.executionGas` prices gas and
///    is not a limit. A payload is for immediate use; it fails once another execution lands.
/// 4. Record `incomplete`. It is routine when a legacy vault lacks liquidity for a large size. Alert
///    on `SearchFailed`, `EthPriceUnavailable`, `GasPriceNotSet`, `NotConfigured` or a failed call.
/// The payload's target function may change across upgrades without any keeper change.
interface IRedemptionOperatorKeeper {
    enum KeeperState {
        // `execPayload` is ready to send.
        Ready,
        // `setKeeperConfig` has not been called.
        NotConfigured,
        // No pair, route and size returned a profit.
        NoOpportunity,
        // No preview was usable, and at least one reverted.
        SearchFailed,
        // The best quote is below `KeeperConfig.minProfit`.
        BelowMinProfit,
        // The ETH/USD feed failed or is stale, so the gas cap cannot be priced.
        EthPriceUnavailable,
        // The call carried no gas price, so the gas cap cannot be checked.
        GasPriceNotSet,
        // The call's gas price is above `maxGasPrice`.
        GasPriceTooHigh
    }

    /// @notice Search and execution policy shared by every keeper.
    /// @param minNotional Smallest stablecoin notional searched, 18 decimals.
    /// @param maxNotional Largest stablecoin notional searched, 18 decimals.
    /// @param minProfit Least expected crvUSD profit worth acting on, and the least a transaction may realize.
    /// @param executionGas Gas units budgeted for one execution when pricing gas.
    /// @param maxGasShareBps Largest share of expected profit that gas may cost. Zero disables the gas cap.
    struct KeeperConfig {
        uint128 minNotional;
        uint128 maxNotional;
        uint128 minProfit;
        uint32 executionGas;
        uint16 maxGasShareBps;
    }

    /// @notice Result of one search, with enough detail to explain an empty result.
    /// @dev `minProfit`, `maxGasPrice` and `sequence` are the values `checker` puts in its payload.
    /// `pairs` counts pairs with a supported underlying and outstanding debt. `quotes` counts funded
    /// route quotes across sizes. `previews` counts handler previews; the reverted and usable counts
    /// separate a market without opportunities from a search that could not see one.
    struct KeeperStatus {
        KeeperState state;
        address pair;
        uint8 routeId;
        address loanAsset;
        uint256 loanAmount;
        uint256 redeemAmount;
        uint256 expectedProfit;
        uint256 minProfit;
        uint256 maxGasPrice;
        uint256 sequence;
        uint256 pairs;
        uint256 quotes;
        uint256 previews;
        uint256 previewsReverted;
        uint256 previewsUsable;
    }

    function checker() external view returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice, KeeperState state, bool incomplete);

    function status() external view returns (KeeperStatus memory);

    function keeperConfig() external view returns (KeeperConfig memory);

    function executionCount() external view returns (uint256);

    function execute(address pair, uint8 routeId, uint256 loanAmount, uint256 minProfit, uint256 maxGasPrice, uint256 sequence) external returns (uint256 profit);

    function isProfitable(uint256 notionalWad) external view returns (address bestPair, uint256 expectedProfit, uint256 redeemAmount, uint8 routeId, address loanAsset, uint256 loanAmount);

    function executeRedemption(address bestPair, uint8 routeId, uint256 loanAmount, uint256 minReusdFromSwap, uint256 minProfit, uint256 maxFeePct) external;
}
