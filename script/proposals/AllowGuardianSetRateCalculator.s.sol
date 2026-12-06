// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Script } from "lib/forge-std/src/Script.sol";
import { console } from "lib/forge-std/src/console.sol";
import { Protocol } from "src/Constants.sol";
import { ICore } from "src/interfaces/ICore.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IVoter } from "src/interfaces/IVoter.sol";

contract AllowGuardianSetRateCalculator is Script {
    ICore public constant CORE = ICore(Protocol.CORE);
    IVoter public constant VOTER = IVoter(Protocol.VOTER);

    string public constant DESCRIPTION = "Add pair rate calculator management to Guardian role";

    function run() public {
        IVoter.Action[] memory actions = buildProposalCalldata();
        printCallData(actions);

        vm.startBroadcast();
        (, address proposer,) = vm.readCallers();
        uint256 proposalId = VOTER.createNewProposal(proposer, actions, DESCRIPTION);
        vm.stopBroadcast();

        console.log("Proposal created by:", proposer);
        console.log("Proposal ID:", proposalId);
    }

    function buildProposalCalldata() public view returns (IVoter.Action[] memory actions) {
        (bool authorized,) = CORE.operatorPermissions(
            Protocol.OPERATOR_GUARDIAN_PROXY, address(0), IResupplyPair.setRateCalculator.selector
        );
        require(!authorized, "Guardian setRateCalculator permission is already enabled");

        actions = new IVoter.Action[](1);

        // Allow the Guardian operator to set the rate calculator on any pair.
        actions[0] = IVoter.Action({
            target: Protocol.CORE,
            data: abi.encodeWithSelector(
                ICore.setOperatorPermissions.selector,
                Protocol.OPERATOR_GUARDIAN_PROXY, // caller: guardian operator
                address(0), // target: any pair
                IResupplyPair.setRateCalculator.selector, // permission selector
                true, // authorized
                address(0) // auth hook
            )
        });
    }

    function printCallData(IVoter.Action[] memory actions) public view {
        for (uint256 i = 0; i < actions.length; i++) {
            console.log("Action", i + 1);
            console.log(actions[i].target);
            console.logBytes(actions[i].data);
            console.log("--------------------------------");
        }
    }
}
