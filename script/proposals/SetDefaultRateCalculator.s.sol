// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { BaseProposal } from "script/proposals/BaseProposal.sol";
import { Protocol } from "src/Constants.sol";
import { CreateXHelper } from "script/utils/CreateXHelper.sol";
import { ICore } from "src/interfaces/ICore.sol";
import { ZeroRateCalculator } from "src/protocol/ZeroRateCalculator.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IVoter } from "src/interfaces/IVoter.sol";
import { ResupplyPairDeployer } from "src/protocol/ResupplyPairDeployer.sol";

contract SetDefaultRateCalculator is BaseProposal, CreateXHelper {
    // Core is the permissioned CreateX deployer for this governance action.
    bytes32 public constant SALT = bytes32(abi.encodePacked(Protocol.CORE, bytes1(0), bytes11("ZeroRateV1")));

    function zeroRateCalculator() public view returns (address) {
        return computeCreate3AddressFromSaltPreimage(SALT, Protocol.CORE, true, false);
    }

    function run() public isBatch(deployer) {
        proposeVote(
            buildProposalCalldata(),
            "Set the default IR calculator to v2.1.3, limit Guardian rate changes to 0% on paused pairs, "
            "and revoke Guardian control of the proposal cooldown"
        );
        if (deployMode == DeployMode.PRODUCTION) executeBatch(true);
    }

    function buildProposalCalldata() public view override returns (IVoter.Action[] memory actions) {
        address calculator = Protocol.INTEREST_RATE_CALCULATOR_V2_1_3;
        require(calculator.code.length > 0, "deploy calculator first");
        ResupplyPairDeployer pairFactory = ResupplyPairDeployer(registry.getAddress("PAIR_DEPLOYER"));
        ResupplyPairDeployer.ConfigData memory config = pairFactory.defaultConfigData();

        actions = new IVoter.Action[](4);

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

        // Deploy the immutable zero-rate calculator and authorization hook at the same address.
        actions[1] = IVoter.Action({
            target: address(createXFactory),
            data: encodeCREATE3Deployment(SALT, type(ZeroRateCalculator).creationCode)
        });

        // Replace proposal 32's unrestricted grant with the checked emergency switch.
        actions[2] = IVoter.Action({
            target: Protocol.CORE,
            data: abi.encodeWithSelector(
                ICore.setOperatorPermissions.selector,
                Protocol.OPERATOR_GUARDIAN_PROXY,
                address(0), // any target passing the hook
                IResupplyPair.setRateCalculator.selector,
                true, // authorized
                zeroRateCalculator() // auth hook
            )
        });

        // Revoke the Guardian's wildcard permission to change the time between proposals.
        actions[3] = setOperatorPermission(
            Protocol.OPERATOR_GUARDIAN_PROXY,
            address(0), // any target
            IVoter.setMinTimeBetweenProposals.selector,
            false // revoke
        );
    }
}
