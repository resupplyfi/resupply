// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { PermissionHelper } from "script/utils/PermissionHelper.sol";
import { Protocol } from "src/Constants.sol";
import { ICore } from "src/interfaces/ICore.sol";
import { IResupplyRegistry } from "src/interfaces/IResupplyRegistry.sol";
import { ZeroRateCalculator } from "src/protocol/ZeroRateCalculator.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IVoter } from "src/interfaces/IVoter.sol";
import { ResupplyPairDeployer } from "src/protocol/ResupplyPairDeployer.sol";

contract SetDefaultRateCalculator is Script {
    string public constant DESCRIPTION = "Set the default rate calculator and limit Guardian control over rate changes and the proposal cooldown";

    function run() external {
        IVoter.Action[] memory actions = buildProposalCalldata();

        vm.startBroadcast();
        (, address proposer,) = vm.readCallers();
        uint256 proposalId = IVoter(Protocol.VOTER).createNewProposal(proposer, actions, DESCRIPTION);
        vm.stopBroadcast();

        console.log("Proposal created by:", proposer);
        console.log("Proposal ID:", proposalId);
    }

    function buildProposalCalldata() public view returns (IVoter.Action[] memory actions) {
        require(block.chainid == 1, "mainnet only");
        address calculator = Protocol.INTEREST_RATE_CALCULATOR_V2_1_3;
        require(calculator.code.length > 0, "deploy calculator first");
        address zero = Protocol.ZERO_RATE_CALCULATOR;
        require(zero.code.length > 0, "deploy zero calculator first");
        require(zero.codehash == keccak256(type(ZeroRateCalculator).runtimeCode), "wrong zero calculator bytecode");
        IResupplyRegistry registry = IResupplyRegistry(Protocol.REGISTRY);
        ResupplyPairDeployer pairFactory = ResupplyPairDeployer(registry.getAddress("PAIR_DEPLOYER"));
        ResupplyPairDeployer.ConfigData memory config = pairFactory.defaultConfigData();

        actions = new IVoter.Action[](3);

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

        // Replace proposal 32's unrestricted grant with the checked emergency switch.
        actions[1] = IVoter.Action({
            target: Protocol.CORE,
            data: abi.encodeWithSelector(
                ICore.setOperatorPermissions.selector,
                Protocol.OPERATOR_GUARDIAN_PROXY,
                address(0), // any target passing the hook
                IResupplyPair.setRateCalculator.selector,
                true, // authorized
                zero // auth hook
            )
        });

        // Revoke the Guardian's wildcard permission to change the time between proposals.
        actions[2] = PermissionHelper.buildOperatorPermissionAction(
            Protocol.OPERATOR_GUARDIAN_PROXY,
            address(0), // any target
            IVoter.setMinTimeBetweenProposals.selector,
            false // revoke
        );
    }
}
