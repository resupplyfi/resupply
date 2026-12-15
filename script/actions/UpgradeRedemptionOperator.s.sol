// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { console } from "forge-std/console.sol";
import { Upgrades } from "@openzeppelin/foundry-upgrades/Upgrades.sol";
import { CreateXHelper } from "script/utils/CreateXHelper.sol";
import { SafeHelper } from "script/utils/SafeHelper.sol";
import { Mainnet, Protocol } from "src/Constants.sol";
import { RedemptionOperator } from "src/dao/operators/RedemptionOperator.sol";
import { IRedemptionOperatorKeeper } from "src/interfaces/IRedemptionOperatorKeeper.sol";
import { IResupplyRegistry } from "src/interfaces/IResupplyRegistry.sol";
import { IUpgradeOperator } from "src/interfaces/IUpgradeOperator.sol";

/// @notice Initial policy for the upgrade. The manager can replace it with setKeeperConfig.
function initialKeeperConfig() pure returns (IRedemptionOperatorKeeper.KeeperConfig memory) {
    uint128[] memory sizes = new uint128[](9);
    sizes[0] = 5000e18;
    sizes[1] = 7500e18;
    sizes[2] = 12_500e18;
    sizes[3] = 20_000e18;
    sizes[4] = 30_000e18;
    sizes[5] = 50_000e18;
    sizes[6] = 80_000e18;
    sizes[7] = 160_000e18;
    sizes[8] = 320_000e18;
    return IRedemptionOperatorKeeper.KeeperConfig({
        minProfit: 10e18, // crvUSD
        executionGas: 1_600_000, // pricing assumption
        maxGasShareBps: 5000, // half the expected profit
        sizes: sizes
    });
}

/// @notice Deploy and upgrade the RedemptionOperator in one deployer Safe transaction.
contract UpgradeRedemptionOperator is SafeHelper, CreateXHelper {
    address internal constant PROXY = Protocol.OPERATOR_REDEMPTION_PROXY;
    address internal constant CURRENT_IMPLEMENTATION = 0x6B7Cde3f1BCeD8E4Cb7150Ba47e20BE71436d8a4;

    /// @notice Simulate both calls without loading a signing wallet.
    function run() external returns (address) {
        _configureSafe(Protocol.DEPLOYER);
        deployMode = DeployMode.PRODUCTION;
        return _buildBatch();
    }

    /// @notice Use --sig "propose()" to sign and submit the batch for Safe approval.
    function propose() external isBatch(Protocol.DEPLOYER) {
        deployMode = DeployMode.PRODUCTION;
        _buildBatch();
        executeBatch(true);
    }

    function _buildBatch() internal returns (address implementation) {
        require(block.chainid == Mainnet.CHAIN_ID, "unsupported chain");
        require(IResupplyRegistry(Protocol.REGISTRY).getAddress("REDEMPTION_OPERATOR") == PROXY, "unexpected proxy");
        require(Upgrades.getImplementationAddress(PROXY) == CURRENT_IMPLEMENTATION, "unexpected implementation");

        // Deploy the implementation with a Safe-bound salt derived from the build.
        bytes memory initCode = type(RedemptionOperator).creationCode;
        bytes32 salt = buildGuardedSalt(Protocol.DEPLOYER, true, false, uint88(uint256(keccak256(initCode))));
        bytes memory result = addToBatch(address(createXFactory), encodeCREATE3Deployment(salt, initCode));
        implementation = abi.decode(result, (address));

        // Upgrade the proxy while preserving the manager and token approvals.
        addToBatch(
            Protocol.OPERATOR_UPGRADE,
            abi.encodeCall(
                IUpgradeOperator.upgradeToAndCall,
                (
                    PROXY,
                    implementation,
                    abi.encodeCall(RedemptionOperator.setKeeperConfig, (initialKeeperConfig())) // install the policy as Core
                )
            )
        );

        require(getTotalBatches() == 1, "batch split across transactions");
        require(Upgrades.getImplementationAddress(PROXY) == implementation, "upgrade failed");
        console.log("RedemptionOperator proxy", PROXY);
        console.log("New implementation", implementation);
    }
}
