// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Test } from "forge-std/Test.sol";
import { Upgrades } from "@openzeppelin/foundry-upgrades/Upgrades.sol";
import { UpgradeRedemptionOperator } from "script/actions/UpgradeRedemptionOperator.s.sol";
import { Protocol } from "src/Constants.sol";
import { IRedemptionOperator } from "src/interfaces/IRedemptionOperator.sol";
import { IRedemptionOperatorKeeper } from "src/interfaces/IRedemptionOperatorKeeper.sol";

contract UpgradeRedemptionOperatorTest is Test {
    function test_UpgradePreservesOperatorStateAndInstallsKeeperConfig() public {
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

        assertEq(abi.encode(operator.keeperConfig()), abi.encode(script.keeperConfig()));
        assertEq(operator.executionCount(), 0);

        // Every keeper size should return a quote, including a valid empty result.
        for (uint256 size = 5000; size <= 80_000; size += 5000) {
            operator.isProfitable(size * 1e18);
        }

        // The single-call search covers the same block. Keepers read it with a gas price.
        vm.txGasPrice(1 gwei);
        IRedemptionOperatorKeeper.KeeperStatus memory current = operator.status();
        assertNotEq(uint8(current.state), uint8(IRedemptionOperatorKeeper.KeeperState.NotConfigured));
        assertNotEq(uint8(current.state), uint8(IRedemptionOperatorKeeper.KeeperState.SearchFailed));
        assertNotEq(uint8(current.state), uint8(IRedemptionOperatorKeeper.KeeperState.GasPriceNotSet));
        assertGt(current.pairs, 0);
        assertGt(current.quotes, 0);
        (bool canExec, bytes memory payload,,,) = operator.checker();
        assertEq(canExec, current.state == IRedemptionOperatorKeeper.KeeperState.Ready);
        assertEq(payload.length != 0, canExec);

        vm.expectRevert("unexpected implementation");
        script.run();
    }
}
