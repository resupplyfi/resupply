// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { ReplaceRateCalculator } from "script/actions/ReplaceRateCalculator.s.sol";
import { Protocol } from "src/Constants.sol";
import { GuardianUpgradeable } from "src/dao/operators/GuardianUpgradeable.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { InterestRateCalculatorV2 } from "src/protocol/InterestRateCalculatorV2.sol";
import { Setup } from "test/integration/Setup.sol";

contract ReplaceRateCalculatorTest is Setup {
    ReplaceRateCalculator public script;

    function setUp() public override {
        super.setUp();
        vm.setEnv("WALLET_TYPE", "local");
        vm.setEnv("SAFE_PROPOSER_PRIVATE_KEY", vm.toString(bytes32(uint256(1))));
        script = new ReplaceRateCalculator();
    }

    function test_CalculatorReplacedOnAllPairs() public {
        script.run();
        InterestRateCalculatorV2 current = InterestRateCalculatorV2(script.CURRENT_RATE_CALCULATOR());
        InterestRateCalculatorV2 calculator = InterestRateCalculatorV2(script.calculator());

        assertEq(calculator.name(), "InterestRateCalculator v2.1.2", "calculator version");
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
        for (uint256 i = 0; i < pairs.length; i++) {
            assertEq(IResupplyPair(pairs[i]).rateCalculator(), address(calculator), "pair calculator");
        }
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
