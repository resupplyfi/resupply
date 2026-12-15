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

/// @notice Deploy and upgrade the RedemptionOperator in one deployer Safe transaction.
contract UpgradeRedemptionOperator is SafeHelper, CreateXHelper {
    address internal constant PROXY = Protocol.OPERATOR_REDEMPTION_PROXY;
    address internal constant CURRENT_IMPLEMENTATION = 0x6B7Cde3f1BCeD8E4Cb7150Ba47e20BE71436d8a4;

    // Keeper policy installed by the upgrade. The manager can change it at any time.
    uint128 internal constant MIN_NOTIONAL = 5000e18;
    uint128 internal constant MAX_NOTIONAL = 320_000e18;
    uint128 internal constant MIN_PROFIT = 10e18;
    uint32 internal constant EXECUTION_GAS = 1_500_000;
    uint16 internal constant MAX_GAS_SHARE_BPS = 5000;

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

        // Upgrade through Core and install the keeper policy in the same call.
        // The proxy is not reinitialized and its allowances are unchanged.
        addToBatch(
            Protocol.OPERATOR_UPGRADE,
            abi.encodeCall(
                IUpgradeOperator.upgradeToAndCall,
                (
                    PROXY,
                    implementation,
                    abi.encodeCall(RedemptionOperator.setKeeperConfig, (keeperConfig()))
                )
            )
        );

        require(getTotalBatches() == 1, "batch split across transactions");
        require(Upgrades.getImplementationAddress(PROXY) == implementation, "upgrade failed");
        console.log("RedemptionOperator proxy", PROXY);
        console.log("New implementation", implementation);
    }

    function keeperConfig() public pure returns (IRedemptionOperatorKeeper.KeeperConfig memory) {
        return IRedemptionOperatorKeeper.KeeperConfig({
            minNotional: MIN_NOTIONAL,
            maxNotional: MAX_NOTIONAL,
            minProfit: MIN_PROFIT, // crvUSD
            executionGas: EXECUTION_GAS,
            maxGasShareBps: MAX_GAS_SHARE_BPS // gas may cost up to half the expected profit
        });
    }
}
