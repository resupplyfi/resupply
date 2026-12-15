// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { IRedemptionOperatorKeeper } from "src/interfaces/IRedemptionOperatorKeeper.sol";

interface IRedemptionOperator is IRedemptionOperatorKeeper {
    function initialize(address manager, address[] calldata callers) external;
    function setApprovals() external;
    function revokeAllApprovals() external;
    function setManager(address manager) external;
    function setApprovedCaller(address caller, bool status) external;
    function setKeeperConfig(KeeperConfig calldata config) external;
    function sweep(address token, address to, uint256 amount) external;
    /// @notice Approve the current redemption handler to spend reUSD.
    function approveRedemptionHandler() external;
    /// @notice Legacy alias for approveRedemptionHandler().
    function approveRH() external;

    function manager() external view returns (address);
}
