// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Test } from "forge-std/Test.sol";
import { Upgrades } from "@openzeppelin/foundry-upgrades/Upgrades.sol";
import { UpgradeRedemptionOperator, initialKeeperConfig } from "script/actions/UpgradeRedemptionOperator.s.sol";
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

        assertEq(abi.encode(operator.keeperConfig()), abi.encode(initialKeeperConfig()));
        assertEq(operator.executionCount(), 0);

        // The legacy single-size reads must still succeed at the incident block.
        for (uint256 size = 5000; size <= 80_000; size += 5000) {
            operator.isProfitable(size * 1e18);
        }

        // At this block some legacy previews revert, but the remaining quotes are unprofitable.
        vm.txGasPrice(1 gwei);
        (bool canExec, bytes memory payload,, IRedemptionOperatorKeeper.KeeperState state, bool incomplete, uint256 expectedProfit) = operator.checker();
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.NoOpportunity));
        assertTrue(incomplete);
        assertFalse(canExec);
        assertEq(payload.length, 0);
        assertEq(expectedProfit, 0);

        vm.expectRevert("unexpected implementation");
        script.run();
    }

    function test_Checker_GasOnFork() public {
        // CI runs this separately in the optimized production build.
        vm.skip(keccak256(bytes(vm.envOr("FOUNDRY_PROFILE", string("")))) == keccak256("ci"), "requires optimized bytecode");
        vm.createSelectFork(vm.envString("MAINNET_URL"), 25_838_236); // highest gas in the replay
        address implementation = new UpgradeRedemptionOperator().run();
        address proxy = Protocol.OPERATOR_REDEMPTION_PROXY;
        vm.cool(proxy);
        vm.cool(implementation);
        vm.cool(Protocol.REGISTRY);
        vm.txGasPrice(block.basefee + 100_000);

        // Reserve intrinsic gas for the call and its four-byte selector.
        bytes memory query = abi.encodeCall(IRedemptionOperatorKeeper.checker, ());
        (bool success, bytes memory capped) = proxy.staticcall{ gas: 16_777_216 - 21_064 }(query);
        assertTrue(success, "checker exceeded the read budget");
        assertTrue(abi.decode(capped, (bool)), "expected a ready quote");

        // A gas-starved preview must not silently change the quote or search diagnostics.
        (bool fullSuccess, bytes memory full) = proxy.staticcall(query);
        assertTrue(fullSuccess);
        assertEq(capped, full);
    }
}
