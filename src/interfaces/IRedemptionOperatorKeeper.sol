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
    /// @dev Append new states at the end. Bots decode these values as uint8.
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

    /// @notice Default grid and common profit and gas policy.
    /// @param minProfit Minimum quoted and realized crvUSD profit before gas, in 18-decimal units.
    /// @param executionGas Gas units budgeted for one execution when pricing gas.
    /// @param maxGasShareBps Largest share of expected profit that gas may cost. Zero disables the gas cap.
    /// @param sizes One to nine nonzero default notionals in 18-decimal units.
    struct KeeperConfig {
        uint128 minProfit;
        uint32 executionGas;
        uint16 maxGasShareBps;
        uint128[] sizes;
    }

    /// @notice Profit is the crvUSD sent to the treasury, before keeper gas costs.
    event RedemptionExecuted(address indexed caller, address indexed pair, uint8 indexed routeId, address loanAsset, uint256 loanAmount, uint256 reusdAmount, uint256 profit);

    function approvedCallers(address caller) external view returns (bool);

    /// @notice Quote all routes at the configured sizes.
    /// @return canExec True when the payload is ready to send.
    /// @return execPayload Call to send to this contract unchanged.
    /// @return maxGasPrice Maximum effective gas price in wei per gas. Uncapped quotes use uint256.max.
    /// @return state Why the payload is or is not ready.
    /// @return incomplete True if any handler preview reverted, even when a quote is ready.
    /// @return expectedProfit Best quoted crvUSD profit before gas (18 decimals), even if filtered by policy.
    function checker() external view returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice, KeeperState state, bool incomplete, uint256 expectedProfit);

    /// @notice Same result and policy as `checker()`, using only the supplied sizes for this call.
    /// @dev Supply 1 to 16 nonzero sizes in 18-decimal units. Ties prefer the lower route ID, then input order.
    /// To split a search, compare expectedProfit across ready results at the same block and gas price.
    function checkerForSizes(uint128[] calldata sizes) external view returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice, KeeperState state, bool incomplete, uint256 expectedProfit);

    function keeperConfig() external view returns (KeeperConfig memory);

    function executionCount() external view returns (uint256);

    /// @notice Execute the payload returned by either checker. Send it unchanged to this proxy.
    /// @dev The loan uses native units. The profit floor covers both swap slippage and redemption fees.
    /// A successful execution advances `executionCount` and invalidates all quotes with the old sequence.
    /// @return profit Realized crvUSD profit before gas, in 18-decimal units.
    function execute(address pair, uint8 routeId, uint256 loanAmount, uint256 minProfit, uint256 maxGasPrice, uint256 sequence) external returns (uint256 profit);
}
