// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Keeper-facing ABI for redemption discovery and execution.
/// @dev New keepers need only `checker`: when it returns true, send `execPayload` to this
/// contract with `maxFeePerGas` no higher than `maxGasPrice`. The payload's target function
/// may change across upgrades without any keeper change.
interface IRedemptionOperatorKeeper {
    enum KeeperState {
        Ready,
        NotConfigured,
        NoOpportunity,
        BelowMinProfit,
        GasPriceTooHigh,
        GasPriceUnavailable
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

    function checker() external view returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice);

    function status() external view returns (KeeperStatus memory);

    function keeperConfig() external view returns (KeeperConfig memory);

    function executionCount() external view returns (uint256);

    function execute(address pair, uint8 routeId, uint256 loanAmount, uint256 minProfit, uint256 maxGasPrice, uint256 sequence) external returns (uint256 profit);

    function isProfitable(uint256 notionalWad) external view returns (address bestPair, uint256 expectedProfit, uint256 redeemAmount, uint8 routeId, address loanAsset, uint256 loanAmount);

    function executeRedemption(address bestPair, uint8 routeId, uint256 loanAmount, uint256 minReusdFromSwap, uint256 minProfit, uint256 maxFeePct) external;
}
