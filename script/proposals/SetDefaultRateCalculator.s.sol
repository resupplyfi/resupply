// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { BaseProposal } from "script/proposals/BaseProposal.sol";
import { Protocol } from "src/Constants.sol";
import { IVoter } from "src/interfaces/IVoter.sol";
import { ResupplyPairDeployer } from "src/protocol/ResupplyPairDeployer.sol";

contract SetDefaultRateCalculator is BaseProposal {
    function run() public isBatch(deployer) {
        proposeVote(buildProposalCalldata(), "Use InterestRateCalculator v2.1.3 for new Resupply pairs");
        if (deployMode == DeployMode.PRODUCTION) executeBatch(true);
    }

    function buildProposalCalldata() public view override returns (IVoter.Action[] memory actions) {
        address calculator = Protocol.INTEREST_RATE_CALCULATOR_V2_1_3;
        require(calculator.code.length > 0, "deploy calculator first");
        ResupplyPairDeployer pairFactory = ResupplyPairDeployer(registry.getAddress("PAIR_DEPLOYER"));
        ResupplyPairDeployer.ConfigData memory config = pairFactory.defaultConfigData();

        // Change only the calculator in the deployer's current defaults.
        actions = new IVoter.Action[](1);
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
    }
}
