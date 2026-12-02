// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { console } from "forge-std/console.sol";
import { BaseAction } from "script/actions/dependencies/BaseAction.sol";
import { CreateXHelper } from "script/utils/CreateXHelper.sol";
import { SafeHelper } from "script/utils/SafeHelper.sol";
import { Protocol } from "src/Constants.sol";
import { GuardianUpgradeable } from "src/dao/operators/GuardianUpgradeable.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IResupplyRegistry } from "src/interfaces/IResupplyRegistry.sol";
import { IUpgradeOperator } from "src/interfaces/IUpgradeOperator.sol";
import { InterestRateCalculatorV2 } from "src/protocol/InterestRateCalculatorV2.sol";

contract ReplaceRateCalculator is SafeHelper, CreateXHelper, BaseAction {
    address public constant deployer = Protocol.DEPLOYER;
    address public constant CURRENT_RATE_CALCULATOR = 0xD3d5C6fc52f3bc29C3aB017d57D9A94A036Ca90f;

    address public calculator;
    address public guardianImplementation;

    function run() public isBatch(deployer) {
        deployMode = DeployMode.FORK;

        buildBatch();
        console.log("Rate calculator:", calculator);
        console.log("Guardian implementation:", guardianImplementation);

        if (deployMode == DeployMode.PRODUCTION) executeBatch(true);
    }

    function buildBatch() internal {
        InterestRateCalculatorV2 current = InterestRateCalculatorV2(CURRENT_RATE_CALCULATOR);

        // 1. Deploy the rate calculator with the current calculator's settings
        calculator = _deploy(
            "InterestRateCalculatorV2 v2.1.3",
            abi.encodePacked(
                vm.getCode("InterestRateCalculatorV2.sol:InterestRateCalculatorV2"),
                abi.encode(
                    Protocol.CORE,
                    current.minimumRate(),
                    current.rateRatioBase(),
                    current.rateRatioBaseCollateral(),
                    current.rateRatioAdditional(),
                    current.priceWatcher()
                )
            )
        );

        require(calculator == Protocol.INTEREST_RATE_CALCULATOR_V2_1_3, "unexpected calculator address");

        // 2. Deploy the Guardian implementation and upgrade the proxy
        guardianImplementation = _deploy(
            "GuardianUpgradeable setRateCalculator",
            vm.getCode("GuardianUpgradeable.sol:GuardianUpgradeable")
        );
        addToBatch(
            Protocol.OPERATOR_UPGRADE,
            abi.encodeWithSelector(
                IUpgradeOperator.upgradeToAndCall.selector,
                Protocol.OPERATOR_GUARDIAN_PROXY, // proxy
                guardianImplementation, // implementation
                "" // no initializer call
            )
        );

        // 3. Switch each pair, then settle its pending interval with the replacement.
        address[] memory pairs = IResupplyRegistry(Protocol.REGISTRY).getAllPairAddresses();
        for (uint256 i = 0; i < pairs.length; i++) {
            addToBatch(
                Protocol.OPERATOR_GUARDIAN_PROXY,
                abi.encodeWithSelector(
                    GuardianUpgradeable.setRateCalculator.selector,
                    pairs[i], // pair
                    calculator, // rate calculator
                    false // preserve the current interest checkpoint
                )
            );
            addToBatch(pairs[i], abi.encodeCall(IResupplyPair.addInterest, (false)));
            require(IResupplyPair(pairs[i]).rateCalculator() == calculator, "rate calculator not set");
        }

        require(getTotalBatches() == 1, "batch split across transactions");
    }

    function _deploy(string memory saltId, bytes memory initCode) internal returns (address deployed) {
        // Permissioned CreateX salt: deployer, no cross-chain protection, then an identifier
        bytes32 salt = bytes32(abi.encodePacked(deployer, bytes1(0x00), bytes11(keccak256(bytes(saltId)))));
        addToBatch(address(createXFactory), encodeCREATE3Deployment(salt, initCode));
        deployed = computeCreate3AddressFromSaltPreimage(salt, deployer, true, false);
        require(deployed.code.length > 0, "deployment failed");
    }
}
