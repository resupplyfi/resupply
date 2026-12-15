// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Keeper-facing ABI for redemption discovery and execution.
/// @dev Confirm `approvedCallers(signer)` once at startup. Each block, use `eth_call` with `gasPrice`
/// set to the expected effective price including the tip. A fee cap alone does not specify this price.
/// Use the provider's full read allowance and omit `from`. Only estimate gas for the returned payload.
/// When `canExec` is true, send `execPayload` unchanged to this operator with `maxFeePerGas` no higher
/// than `maxGasPrice`. Refresh stale quotes. The configured execution gas is a pricing assumption.
/// Record `incomplete` even when a quote is usable. Alert on failed reads, `SearchFailed`,
/// `EthPriceUnavailable`, `GasPriceNotSet` or `NotConfigured`.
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
    /// @param minNotional Default minimum stablecoin notional, 18 decimals.
    /// @param maxNotional Default maximum stablecoin notional, 18 decimals.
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

    function approvedCallers(address caller) external view returns (bool);

    /// @notice Search the configured default range.
    function checker() external view returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice, KeeperState state, bool incomplete);

    /// @notice Run the default search with caller-selected bounds in 18-decimal units.
    /// @dev The upper bound can be at most 256 times the lower. Profit and gas policy stay unchanged.
    function checkerForRange(uint128 minNotional, uint128 maxNotional) external view returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice, KeeperState state, bool incomplete);

    /// @notice Quote only the requested notionals across all routes, with the same profit and gas policy.
    /// @dev Supply 1 to 16 nonzero sizes in 18-decimal units. Ties prefer the lower route ID, then input order.
    /// If the provider's read budget is too small, split the list across calls at the same block.
    function checkerForSizes(uint128[] calldata sizes) external view returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice, KeeperState state, bool incomplete);

    function status() external view returns (KeeperStatus memory);

    function keeperConfig() external view returns (KeeperConfig memory);

    function executionCount() external view returns (uint256);

    function execute(address pair, uint8 routeId, uint256 loanAmount, uint256 minProfit, uint256 maxGasPrice, uint256 sequence) external returns (uint256 profit);

    function isProfitable(uint256 notionalWad) external view returns (address bestPair, uint256 expectedProfit, uint256 redeemAmount, uint8 routeId, address loanAsset, uint256 loanAmount);

    function executeRedemption(address bestPair, uint8 routeId, uint256 loanAmount, uint256 minReusdFromSwap, uint256 minProfit, uint256 maxFeePct) external;
}
