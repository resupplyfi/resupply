// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { SetDefaultRateCalculator } from "script/proposals/SetDefaultRateCalculator.s.sol";
import { Mainnet, Protocol } from "src/Constants.sol";
import { GuardianUpgradeable } from "src/dao/operators/GuardianUpgradeable.sol";
import { ICore } from "src/interfaces/ICore.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IVoter } from "src/interfaces/IVoter.sol";
import { ResupplyPairDeployer } from "src/protocol/ResupplyPairDeployer.sol";
import { BaseProposalTest } from "test/integration/proposals/BaseProposalTest.sol";

contract SetDefaultRateCalculatorTest is BaseProposalTest {
    SetDefaultRateCalculator public script;
    ResupplyPairDeployer public factory;

    function setUp() public override {
        // Both deployments and the pair migration are final at the end of this block.
        vm.createSelectFork(vm.envString("MAINNET_URL"), 26_556_709);
        pairs = registry.getAllPairAddresses();
        factory = ResupplyPairDeployer(registry.getAddress("PAIR_DEPLOYER"));
        script = new SetDefaultRateCalculator();
    }

    function test_RejectsProposalBeforeCalculatorDeployment() public {
        vm.createSelectFork(vm.envString("MAINNET_URL"), 26_556_708);
        SetDefaultRateCalculator proposal = new SetDefaultRateCalculator();
        vm.expectRevert("deploy calculator first");
        proposal.buildProposalCalldata();
    }

    function test_ProposalPayload() public view {
        IVoter.Action[] memory actions = script.buildProposalCalldata();
        assertEq(actions.length, 2, "unexpected action count");

        ResupplyPairDeployer.ConfigData memory config = factory.defaultConfigData();
        assertEq(actions[0].target, address(factory), "wrong deployer target");
        assertEq(
            actions[0].data,
            abi.encodeCall(
                ResupplyPairDeployer.setDefaultConfigData,
                (
                    config.oracle,
                    Protocol.INTEREST_RATE_CALCULATOR_V2_1_3,
                    config.maxLTV,
                    config.initialBorrowLimit,
                    config.liquidationFee,
                    config.mintFee,
                    config.protocolRedemptionFee
                )
            ),
            "wrong deployer defaults"
        );

        assertEq(actions[1].target, Protocol.CORE, "wrong permission target");
        assertEq(
            actions[1].data,
            abi.encodeWithSelector(
                ICore.setOperatorPermissions.selector,
                Protocol.OPERATOR_GUARDIAN_PROXY,
                address(0), // any pair
                IResupplyPair.setRateCalculator.selector,
                false, // revoke
                address(0) // auth hook
            ),
            "wrong Guardian permission"
        );
    }

    function test_ProposalSetsDefaultAndRevokesGuardianPermission() public {
        GuardianUpgradeable guardian = GuardianUpgradeable(Protocol.OPERATOR_GUARDIAN_PROXY);
        GuardianUpgradeable.Permissions memory expectedPermissions = guardian.viewPermissions();
        assertTrue(expectedPermissions.setRateCalculator, "Guardian permission already revoked");
        expectedPermissions.setRateCalculator = false;

        ResupplyPairDeployer.ConfigData memory expectedConfig = factory.defaultConfigData();
        assertNotEq(expectedConfig.rateCalculator, Protocol.INTEREST_RATE_CALCULATOR_V2_1_3, "default already updated");
        expectedConfig.rateCalculator = Protocol.INTEREST_RATE_CALCULATOR_V2_1_3;

        uint256 proposalId = createProposal(script.buildProposalCalldata());
        simulatePassingVote(proposalId);
        executeProposal(proposalId);

        assertEq(abi.encode(factory.defaultConfigData()), abi.encode(expectedConfig), "deployer defaults");
        assertEq(abi.encode(guardian.viewPermissions()), abi.encode(expectedPermissions), "Guardian permissions");

        vm.prank(address(core));
        address newPair = factory.deployWithDefaultConfig(
            0, // CurveLend
            Mainnet.CURVELEND_SFRXUSD_CRVUSD,
            Mainnet.CONVEX_BOOSTER,
            Mainnet.CURVELEND_SFRXUSD_CRVUSD_ID
        );
        assertEq(IResupplyPair(newPair).rateCalculator(), expectedConfig.rateCalculator, "new pair calculator");

        vm.prank(guardian.guardian());
        vm.expectRevert("!authorized");
        guardian.setRateCalculator(pairs[0], Protocol.INTEREST_RATE_CALCULATOR_V2_1_3, false);
    }
}
