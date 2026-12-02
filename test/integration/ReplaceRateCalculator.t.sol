// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { ReplaceRateCalculator } from "script/actions/ReplaceRateCalculator.s.sol";
import { SetDefaultRateCalculator } from "script/proposals/SetDefaultRateCalculator.s.sol";
import { Mainnet, Protocol } from "src/Constants.sol";
import { GuardianUpgradeable } from "src/dao/operators/GuardianUpgradeable.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IVoter } from "src/interfaces/IVoter.sol";
import { InterestRateCalculatorV2 } from "src/protocol/InterestRateCalculatorV2.sol";
import { ResupplyPairDeployer } from "src/protocol/ResupplyPairDeployer.sol";
import { BaseProposalTest } from "test/integration/proposals/BaseProposalTest.sol";

contract ReplaceRateCalculatorTest is BaseProposalTest {
    ReplaceRateCalculator public script;

    function setUp() public override {
        // Exercise the transition from the deployed v2.1.1 calculator, even after the rollout.
        vm.createSelectFork(vm.envString("MAINNET_URL"), 26_539_690);
        pairs = registry.getAllPairAddresses();
        vm.setEnv("WALLET_TYPE", "local");
        vm.setEnv("SAFE_PROPOSER_PRIVATE_KEY", vm.toString(bytes32(uint256(1))));
        script = new ReplaceRateCalculator();
    }

    function test_CalculatorReplacedOnAllPairs() public {
        // Give every pair a pending interval and require the replacement to settle each one.
        skip(12);
        vm.roll(block.number + 1);
        bytes memory getNewRate = abi.encodeWithSelector(InterestRateCalculatorV2.getNewRate.selector);
        vm.expectCall(script.CURRENT_RATE_CALCULATOR(), getNewRate, 0);
        vm.expectCall(Protocol.INTEREST_RATE_CALCULATOR_V2_1_3, getNewRate, uint64(pairs.length));
        script.run();
        InterestRateCalculatorV2 current = InterestRateCalculatorV2(script.CURRENT_RATE_CALCULATOR());
        InterestRateCalculatorV2 calculator = InterestRateCalculatorV2(script.calculator());

        assertEq(calculator.name(), "InterestRateCalculator v2.1.3", "calculator version");
        assertEq(address(calculator.core()), Protocol.CORE, "calculator core");
        assertEq(calculator.minimumRate(), current.minimumRate(), "minimum rate");
        assertEq(calculator.rateRatioBase(), current.rateRatioBase(), "rate ratio base");
        assertEq(calculator.rateRatioBaseCollateral(), current.rateRatioBaseCollateral(), "rate ratio base collateral");
        assertEq(calculator.rateRatioAdditional(), current.rateRatioAdditional(), "rate ratio additional");
        assertEq(calculator.priceWatcher(), current.priceWatcher(), "price watcher");

        assertTrue(
            GuardianUpgradeable(Protocol.OPERATOR_GUARDIAN_PROXY).viewPermissions().setRateCalculator,
            "guardian permission"
        );
        assertEq(pairs.length, 22, "pair count");
        (uint256 calls,) = script.getBatchInfo(0);
        assertEq(calls, 3 + 2 * pairs.length, "batch call count");
        for (uint256 i = 0; i < pairs.length; i++) {
            IResupplyPair pair = IResupplyPair(pairs[i]);
            assertEq(pair.rateCalculator(), address(calculator), "pair calculator");
            (uint64 lastTimestamp,,) = pair.currentRateInfo();
            assertEq(lastTimestamp, block.timestamp, "pair checkpoint");
        }
    }

    function test_ProposalSetsOnlyTheDefaultCalculator() public {
        SetDefaultRateCalculator proposal = new SetDefaultRateCalculator();
        vm.expectRevert("deploy calculator first");
        proposal.buildProposalCalldata();

        script.run();
        ResupplyPairDeployer factory = ResupplyPairDeployer(registry.getAddress("PAIR_DEPLOYER"));
        ResupplyPairDeployer.ConfigData memory expected = factory.defaultConfigData();
        assertEq(expected.rateCalculator, script.CURRENT_RATE_CALCULATOR());
        expected.rateCalculator = script.calculator();

        IVoter.Action[] memory actions = proposal.buildProposalCalldata();
        assertEq(actions.length, 1);
        assertEq(actions[0].target, address(factory));
        uint256 proposalId = createProposal(actions);
        simulatePassingVote(proposalId);
        executeProposal(proposalId);
        assertEq(abi.encode(factory.defaultConfigData()), abi.encode(expected), "deployer defaults");

        vm.prank(address(core));
        address newPair = factory.deployWithDefaultConfig(
            0, // CurveLend
            Mainnet.CURVELEND_SFRXUSD_CRVUSD,
            Mainnet.CONVEX_BOOSTER,
            Mainnet.CURVELEND_SFRXUSD_CRVUSD_ID
        );
        assertEq(IResupplyPair(newPair).rateCalculator(), script.calculator(), "new pair calculator");
    }

    function test_InterestUnchangedAfterReplacement() public {
        uint256 snapshot = vm.snapshotState();

        // Current calculator: accrue now, then again after a day
        for (uint256 i = 0; i < pairs.length; i++) {
            IResupplyPair(pairs[i]).addInterest(false);
        }
        uint256[] memory expected = _accrueAfter(1 days);

        // New calculator: the replacement accrues now, then again after a day
        vm.revertToState(snapshot);
        script.run();
        uint256[] memory actual = _accrueAfter(1 days);

        for (uint256 i = 0; i < pairs.length; i++) {
            assertEq(actual[i], expected[i], "interest changed");
        }
    }

    function _accrueAfter(uint256 time) internal returns (uint256[] memory interest) {
        skip(time);
        vm.roll(block.number + time / 12);
        interest = new uint256[](pairs.length);
        for (uint256 i = 0; i < pairs.length; i++) {
            (interest[i],,,) = IResupplyPair(pairs[i]).addInterest(false);
        }
    }
}
