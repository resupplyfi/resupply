// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Keeper-facing ABI for redemption discovery and execution.
/// @dev Check approvedCallers(signer) at startup. Send ready payloads unchanged to this operator.
/// Record partial searches and alert on failed reads, SearchFailed or NotConfigured.
interface IRedemptionOperatorKeeper {
    /// @dev Append new statuses at the end. Bots decode these values as uint8.
    enum CheckerStatus {
        // `execPayload` is ready to send.
        Ready,
        // `setKeeperConfig` has not been called.
        NotConfigured,
        // No pair, route and size returned a profit.
        NoOpportunity,
        // No preview was usable, and at least one reverted.
        SearchFailed,
        // The best quote is below `KeeperConfig.minProfit`.
        BelowMinProfit
    }

    /// @notice Default grid and minimum profit.
    /// @param minProfit Minimum quoted and realized crvUSD profit before gas, in 18-decimal units.
    /// @param loanSizes One to nine nonzero loan amounts scaled by 1e18, including USDC.
    struct KeeperConfig {
        uint128 minProfit;
        uint128[] loanSizes;
    }

    /// @notice Profit is the crvUSD sent to the treasury, before keeper gas costs.
    event RedemptionExecuted(
        address indexed caller,
        address indexed pair,
        uint8 indexed routeId,
        address loanAsset,
        uint256 loanAmount,
        uint256 reusdAmount,
        uint256 profit
    );

    /// @notice Whether this address may execute redemptions. Anyone may request a quote.
    function approvedCallers(address caller) external view returns (bool);

    /// @notice Select the highest absolute crvUSD profit across eligible pairs, routes and configured loan sizes.
    /// @dev Both checkers break ties by lower route ID, then loan size input order, then registry order for equal pair outputs.
    /// @return canExec True when the payload is ready to send.
    /// @return execPayload Call to send to this contract unchanged.
    /// @return status Why the payload is or is not ready.
    /// @return incompleteSearch True if any handler preview reverted, even when a quote is ready.
    /// @return expectedProfit Best quoted crvUSD profit before gas (18 decimals), even if filtered by policy.
    function checker()
        external
        view
        returns (
            bool canExec,
            bytes memory execPayload,
            CheckerStatus status,
            bool incompleteSearch,
            uint256 expectedProfit
        );

    /// @notice Same result and policy as `checker()`, using only the supplied loan sizes for this call.
    /// @dev For split searches, compare expectedProfit across ready results at the same block.
    /// @param loanSizes One to 16 nonzero loan amounts scaled by 1e18, including USDC.
    function checkerForSizes(uint128[] calldata loanSizes)
        external
        view
        returns (
            bool canExec,
            bytes memory execPayload,
            CheckerStatus status,
            bool incompleteSearch,
            uint256 expectedProfit
        );

    /// @notice Default loan sizes and the minimum profit used by both checkers.
    function keeperConfig() external view returns (KeeperConfig memory);

    /// @notice Current nonce shared by all keepers. Each successful redemption invalidates all earlier quotes.
    function executionNonce() external view returns (uint256);

    /// @notice Execute a redemption as an approved caller and transfer the surplus to the treasury.
    /// @dev Both checkers encode the configured minimum. A direct caller may supply a different nonzero floor.
    /// @param pair Resupply pair to redeem against.
    /// @param routeId Loan asset and pair underlying. 1 = crvUSD/crvUSD, 2 = crvUSD/frxUSD, 3 = USDC/frxUSD.
    /// @param loanAmount Flash loan in native units (18 decimals for crvUSD, 6 for USDC).
    /// @param minProfit Minimum crvUSD surplus after fees and repayment, scaled by 1e18. Gas is excluded.
    /// @param nonce Must equal executionNonce() at execution time.
    function executeRedemption(
        address pair,
        uint8 routeId,
        uint256 loanAmount,
        uint256 minProfit,
        uint256 nonce
    ) external;
}
