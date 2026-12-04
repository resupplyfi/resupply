// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { BaseProposal } from "script/proposals/BaseProposal.sol";
import { Protocol } from "src/Constants.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IVoter } from "src/interfaces/IVoter.sol";
import { ResupplyPairDeployer } from "src/protocol/ResupplyPairDeployer.sol";

contract SetDefaultRateCalculator is BaseProposal {
    function run() public isBatch(deployer) {
        proposeVote(
            buildProposalCalldata(),
            "Set the default rate calculator to v2.1.3 and revoke the Guardian's rate calculator permission"
        );
        if (deployMode == DeployMode.PRODUCTION) executeBatch(true);
    }

    function buildProposalCalldata() public view override returns (IVoter.Action[] memory actions) {
        address calculator = Protocol.INTEREST_RATE_CALCULATOR_V2_1_3;
        require(calculator.code.length > 0, "deploy calculator first");
        ResupplyPairDeployer pairFactory = ResupplyPairDeployer(registry.getAddress("PAIR_DEPLOYER"));
        ResupplyPairDeployer.ConfigData memory config = pairFactory.defaultConfigData();

        actions = new IVoter.Action[](2);

        // Change only the calculator in the deployer's current defaults.
        actions[0] = IVoter.Action({
            target: address(pairFactory),
            data: abi.encodeWithSelector(
                ResupplyPairDeployer.setDefaultConfigData.selector,
                config.oracle,
                calculator, // replacement for future pairs
                config.maxLTV,
                config.initialBorrowLimit,
                config.liquidationFee,
                config.mintFee,
                config.protocolRedemptionFee
            )
        });

        // Revoke the wildcard permission granted by proposal 32.
        actions[1] = setOperatorPermission(
            Protocol.OPERATOR_GUARDIAN_PROXY,
            address(0), // any pair
            IResupplyPair.setRateCalculator.selector,
            false // revoke
        );
    }
}
