// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Test } from "forge-std/Test.sol";
import { Upgrades } from "@openzeppelin/foundry-upgrades/Upgrades.sol";
import { UpgradeRedemptionOperator } from "script/actions/UpgradeRedemptionOperator.s.sol";
import { Protocol } from "src/Constants.sol";
import { IRedemptionOperator } from "src/interfaces/IRedemptionOperator.sol";

contract UpgradeRedemptionOperatorTest is Test {
    function test_UpgradePreservesOperatorStateAndRestoresQuotes() public {
        vm.createSelectFork(vm.envString("MAINNET_URL"), 26_585_693);
        IRedemptionOperator operator = IRedemptionOperator(Protocol.OPERATOR_REDEMPTION_PROXY);
        address previous = Upgrades.getImplementationAddress(address(operator));
        address manager = operator.manager();
        address worker = 0x1ba323F8a6544b81Dc1F068b1400A6ebe7Ea0f52;
        assertTrue(operator.approvedCallers(worker));

        UpgradeRedemptionOperator script = new UpgradeRedemptionOperator();
        address implementation = script.run();

        (uint256 calls,) = script.getBatchInfo(0);
        assertEq(script.getTotalBatches(), 1);
        assertEq(calls, 2);
        assertNotEq(implementation, previous);
        assertEq(Upgrades.getImplementationAddress(address(operator)), implementation);
        assertEq(operator.manager(), manager);
        assertTrue(operator.approvedCallers(worker));

        // Every keeper size should return a quote, including a valid empty result.
        for (uint256 size = 5000; size <= 80_000; size += 5000) {
            operator.isProfitable(size * 1e18);
        }

        vm.expectRevert("unexpected implementation");
        script.run();
    }
}
