// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { AllowGuardianSetRateCalculator } from "script/proposals/AllowGuardianSetRateCalculator.s.sol";
import { Protocol } from "src/Constants.sol";
import { GuardianUpgradeable } from "src/dao/operators/GuardianUpgradeable.sol";
import { ICore } from "src/interfaces/ICore.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IUpgradeOperator } from "src/interfaces/IUpgradeOperator.sol";
import { IVoter } from "src/interfaces/IVoter.sol";
import { BaseProposalTest } from "test/integration/proposals/BaseProposalTest.sol";

contract AllowGuardianSetRateCalculatorTest is BaseProposalTest {
    uint256 public constant PROP_ID = 32;

    AllowGuardianSetRateCalculator public script;

    function setUp() public override {
        super.setUp();
        if (isProposalProcessed(PROP_ID)) vm.skip(true);
        script = new AllowGuardianSetRateCalculator();
    }

    function test_ProposalPayload() public view {
        IVoter.Action[] memory actions = script.buildProposalCalldata();

        assertEq(actions.length, 1, "unexpected action count");
        assertEq(actions[0].target, Protocol.CORE, "action target");
        assertEq(
            keccak256(actions[0].data),
            keccak256(
                abi.encodeWithSelector(
                    ICore.setOperatorPermissions.selector,
                    Protocol.OPERATOR_GUARDIAN_PROXY, // caller: guardian operator
                    address(0), // target: any pair
                    IResupplyPair.setRateCalculator.selector, // permission selector
                    true, // authorized
                    address(0) // auth hook
                )
            ),
            "action calldata"
        );
    }

    function test_ProposalAllowsGuardianToSetRateCalculatorOnAllPairs() public {
        GuardianUpgradeable guardianOperator = GuardianUpgradeable(Protocol.OPERATOR_GUARDIAN_PROXY);
        address guardian = guardianOperator.guardian();
        address newCalculator = makeAddr("newCalculator");

        // Upgrade the Guardian proxy to the implementation with setRateCalculator.
        address implementation = address(new GuardianUpgradeable());
        vm.prank(guardian);
        IUpgradeOperator(Protocol.OPERATOR_UPGRADE).upgradeToAndCall(address(guardianOperator), implementation, "");

        assertFalse(guardianOperator.viewPermissions().setRateCalculator, "sanity: permission enabled before proposal");
        vm.prank(guardian);
        vm.expectRevert("!authorized");
        guardianOperator.setRateCalculator(pairs[0], newCalculator, true);

        uint256 proposalId = createProposal(script.buildProposalCalldata());
        simulatePassingVote(proposalId);
        executeProposal(proposalId);

        assertTrue(guardianOperator.viewPermissions().setRateCalculator, "permission not granted");
        for (uint256 i = 0; i < pairs.length; i++) {
            vm.prank(guardian);
            guardianOperator.setRateCalculator(pairs[i], newCalculator, true);
            assertEq(IResupplyPair(pairs[i]).rateCalculator(), newCalculator, "rate calculator not set");
        }
    }
}
