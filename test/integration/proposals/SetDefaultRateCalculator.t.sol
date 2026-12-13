// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { DeployZeroRateCalculator } from "script/actions/DeployZeroRateCalculator.s.sol";
import { SetDefaultRateCalculator } from "script/proposals/SetDefaultRateCalculator.s.sol";
import { Mainnet, Protocol } from "src/Constants.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IAuthHook } from "src/interfaces/IAuthHook.sol";
import { IERC4626 } from "src/interfaces/IERC4626.sol";
import { IRateCalculator } from "src/interfaces/IRateCalculator.sol";
import { ZeroRateCalculator } from "src/protocol/ZeroRateCalculator.sol";
import { GuardianUpgradeable } from "src/dao/operators/GuardianUpgradeable.sol";
import { ICore } from "src/interfaces/ICore.sol";
import { IResupplyPairErrors } from "src/protocol/pair/IResupplyPairErrors.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IVoter } from "src/interfaces/IVoter.sol";
import { ResupplyPairDeployer } from "src/protocol/ResupplyPairDeployer.sol";
import { BaseProposalTest } from "test/integration/proposals/BaseProposalTest.sol";

contract SetDefaultRateCalculatorTest is BaseProposalTest {
    SetDefaultRateCalculator public script;
    ResupplyPairDeployer public factory;

    GuardianUpgradeable constant GUARDIAN = GuardianUpgradeable(Protocol.OPERATOR_GUARDIAN_PROXY);
    address constant NORMAL = Protocol.INTEREST_RATE_CALCULATOR_V2_1_3;
    ZeroRateCalculator zero;

    function setUp() public override {
        // The v2.1.3 migration is final at the end of this block.
        vm.createSelectFork(vm.envString("MAINNET_URL"), 26_556_709);
        pairs = registry.getAllPairAddresses();
        factory = ResupplyPairDeployer(registry.getAddress("PAIR_DEPLOYER"));
        script = new SetDefaultRateCalculator();
        zero = ZeroRateCalculator(Protocol.ZERO_RATE_CALCULATOR);
        if (keccak256(bytes(vm.envOr("FOUNDRY_PROFILE", string("default")))) == keccak256("ci")) {
            // The unoptimized CI build has different CREATE2 init code.
            vm.etch(address(zero), type(ZeroRateCalculator).runtimeCode);
        } else {
            assertEq(new DeployZeroRateCalculator().run(), address(zero));
        }
    }

    function test_RejectsProposalBeforeCalculatorDeployment() public {
        vm.createSelectFork(vm.envString("MAINNET_URL"), 26_556_708);
        SetDefaultRateCalculator proposal = new SetDefaultRateCalculator();
        vm.expectRevert("deploy calculator first");
        proposal.buildProposalCalldata();
    }

    function test_RejectsMissingZeroCalculator() public {
        vm.etch(address(zero), hex"");
        vm.expectRevert("deploy zero calculator first");
        script.buildProposalCalldata();
    }

    function test_RejectsWrongZeroCalculatorCode() public {
        vm.etch(address(zero), NORMAL.code);
        vm.expectRevert("wrong zero calculator bytecode");
        script.buildProposalCalldata();
    }

    function test_ProposalPayload() public view {
        IVoter.Action[] memory actions = script.buildProposalCalldata();
        assertEq(actions.length, 3, "unexpected action count");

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
                true, // authorized
                address(zero) // auth hook
            ),
            "wrong Guardian permission"
        );

        assertEq(actions[2].target, Protocol.CORE);
        assertEq(
            actions[2].data,
            abi.encodeCall(
                ICore.setOperatorPermissions,
                (address(GUARDIAN), address(0), IVoter.setMinTimeBetweenProposals.selector, false, IAuthHook(address(0)))
            )
        );
    }

    function _pass(IVoter.Action[] memory actions) internal {
        uint256 id = createProposal(actions);
        simulatePassingVote(id);
        executeProposal(id);
    }

    function test_ProposalInstallsHookAndKeepsOtherDefaults() public {
        ResupplyPairDeployer.ConfigData memory expected = factory.defaultConfigData();
        expected.rateCalculator = NORMAL;
        _pass(script.buildProposalCalldata());
        assertEq(abi.encode(factory.defaultConfigData()), abi.encode(expected));
        assertEq(address(zero).codehash, keccak256(type(ZeroRateCalculator).runtimeCode));
        (bool enabled, IAuthHook hook) = core.operatorPermissions(address(GUARDIAN), address(0), IResupplyPair.setRateCalculator.selector);
        assertTrue(enabled);
        assertEq(address(hook), address(zero));

        vm.prank(address(core));
        address newPair = factory.deployWithDefaultConfig(
            0, // CurveLend
            Mainnet.CURVELEND_SFRXUSD_CRVUSD,
            Mainnet.CONVEX_BOOSTER,
            Mainnet.CURVELEND_SFRXUSD_CRVUSD_ID
        );
        assertEq(IResupplyPair(newPair).rateCalculator(), NORMAL);
    }

    function test_ProposalRevokesGuardianCooldownPermission() public {
        uint256 cooldown = voter.minTimeBetweenProposals();
        bytes4 selector = IVoter.setMinTimeBetweenProposals.selector;
        assertTrue(GUARDIAN.hasPermission(address(voter), selector));

        _pass(script.buildProposalCalldata());

        assertEq(voter.minTimeBetweenProposals(), cooldown);
        assertFalse(GUARDIAN.hasPermission(address(voter), selector));
        vm.prank(address(GUARDIAN));
        vm.expectRevert("!authorized");
        core.execute(address(voter), abi.encodeCall(IVoter.setMinTimeBetweenProposals, (cooldown + 1)));
    }

    function test_OnlyPausedRegisteredPairsCanEnterZeroWithoutAccruing() public {
        _pass(script.buildProposalCalldata());
        address pair = pairs[2];
        address unregistered = makeAddr("unregistered");
        vm.mockCall(unregistered, abi.encodeCall(IResupplyPair.name, ()), abi.encode(IResupplyPair(pair).name()));

        vm.startPrank(GUARDIAN.guardian());
        vm.expectRevert("Auth PreHook Failed");
        GUARDIAN.setRateCalculator(unregistered, address(zero), false);
        vm.expectRevert("Auth PreHook Failed");
        GUARDIAN.setRateCalculator(pair, address(zero), false);
        GUARDIAN.pausePair(pair);
        vm.expectRevert("Auth PreHook Failed");
        GUARDIAN.setRateCalculator(pair, address(zero), true);
        GUARDIAN.setRateCalculator(pair, address(zero), false);
        vm.expectRevert("Auth PreHook Failed");
        GUARDIAN.setRateCalculator(pair, NORMAL, false);
        vm.stopPrank();
    }

    function test_CoreCanAuthorizeAnotherOperatorWithTheSameRestrictions() public {
        _pass(script.buildProposalCalldata());
        address pair = pairs[2];
        address operator = makeAddr("replacementOperator");
        bytes memory allowedCall = abi.encodeCall(IResupplyPair.setRateCalculator, (address(zero), false));

        vm.prank(GUARDIAN.guardian());
        GUARDIAN.pausePair(pair);
        vm.prank(operator);
        vm.expectRevert("!authorized");
        core.execute(pair, allowedCall);

        vm.prank(address(core));
        core.setOperatorPermissions(operator, pair, IResupplyPair.setRateCalculator.selector, true, zero);

        vm.startPrank(operator);
        vm.expectRevert("Auth PreHook Failed");
        core.execute(pair, abi.encodeCall(IResupplyPair.setRateCalculator, (NORMAL, false)));
        core.execute(pair, allowedCall);
        vm.stopPrank();
        assertEq(IResupplyPair(pair).rateCalculator(), address(zero));
    }

    function _freeze(IResupplyPair pair) internal {
        (uint64 lastCheckpoint,,) = pair.currentRateInfo();
        vm.startPrank(GUARDIAN.guardian());
        GUARDIAN.pausePair(address(pair));
        GUARDIAN.setRateCalculator(address(pair), address(zero), false);
        vm.stopPrank();

        assertEq(pair.rateCalculator(), address(zero));
        (uint64 timestamp,,) = pair.currentRateInfo();
        assertEq(timestamp, lastCheckpoint);
    }

    function test_GuardianCanSwitchWhenCheckpointReverts() public {
        _pass(script.buildProposalCalldata());
        IResupplyPair pair = IResupplyPair(pairs[2]);
        vm.mockCallRevert(address(pair), abi.encodeCall(pair.addInterest, (false)), "checkpoint offline");
        _freeze(pair);
        vm.clearMockedCalls();

        // A separate permissionless checkpoint settles the entire interval at zero.
        vm.prank(user);
        (uint256 interest,,,) = pair.addInterest(false);
        assertEq(interest, 0);
        (uint64 timestamp, uint64 rate,) = pair.currentRateInfo();
        assertEq(timestamp, block.timestamp);
        assertEq(rate, 0);
    }

    function test_OnlyFailedQuotesRequireMinimumGas() public {
        _pass(script.buildProposalCalldata());
        address vault = IResupplyPair(pairs[2]).collateral();
        bytes memory quote = abi.encodeCall(IERC4626.convertToShares, (1e18));
        uint128 previousShares = 1e18;
        vm.mockCallRevert(vault, quote, "vault offline");

        // Only half of the call's gas goes to the quote, even if the vault reverts immediately.
        vm.expectRevert("insufficient gas for quote");
        zero.getNewRate{gas: 500_000}(vault, 1 days, previousShares);

        (uint64 rate, uint128 shares) = zero.getNewRate{gas: 700_000}(vault, 1 days, previousShares);
        assertEq(rate, 0);
        assertEq(shares, previousShares);

        vm.clearMockedCalls();
        vm.mockCall(vault, quote, abi.encode(previousShares + 1));
        (rate, shares) = zero.getNewRate{gas: 500_000}(vault, 1 days, previousShares);
        assertEq(rate, 0);
        assertEq(shares, previousShares + 1);
    }

    function test_RecoveryCheckpointsAnIdlePair() public {
        _pass(script.buildProposalCalldata());
        IResupplyPair pair = IResupplyPair(pairs[2]);
        _freeze(pair);
        // No one interacts with the pair until the recovery vote executes.
        _recover(pair);
    }

    function test_LegacyPairEmergencyAndRecovery() public {
        _roundTrip(IResupplyPair(pairs[2])); // CurveLend crvUSD/sUSDe, v3.0.0
    }

    function test_RefreshingPairEmergencyAndRecovery() public {
        _roundTrip(IResupplyPair(pairs[19])); // CurveLendV2 crvUSD/sDOLA, v3.0.4
    }

    function _roundTrip(IResupplyPair pair) internal {
        _pass(script.buildProposalCalldata());
        IERC20 underlying = IERC20(pair.underlying());
        uint256 loan = 4 * pair.minimumBorrowAmount();
        deal(address(underlying), user, 2 * loan);
        vm.startPrank(user);
        underlying.approve(address(pair), 2 * loan);
        uint256 shares = pair.borrow(loan, 2 * loan, user);
        IERC20(Protocol.STABLECOIN).approve(address(pair), type(uint256).max);
        vm.stopPrank();

        (uint128 debt,) = pair.totalBorrow();
        skip(1 days);
        // Neither a failed old calculator nor an unreadable share price should prevent the freeze.
        address vault = pair.collateral();
        vm.mockCallRevert(NORMAL, abi.encodeWithSelector(IRateCalculator.getNewRate.selector), "old calculator offline");
        vm.mockCallRevert(vault, abi.encodeCall(IERC4626.convertToShares, (1e18)), "vault offline");
        _freeze(pair);
        (uint128 frozenDebt,) = pair.totalBorrow();
        assertEq(frozenDebt, debt);

        skip(2 days);
        vm.startPrank(user);
        vm.expectPartialRevert(IResupplyPairErrors.InsufficientDebtAvailable.selector);
        pair.borrow(loan, 0, user);
        uint256 repaid = pair.repay(shares / 2, user);
        vm.stopPrank();
        assertGt(repaid, 0);
        (uint64 timestamp, uint64 rate,) = pair.currentRateInfo();
        assertEq(timestamp, block.timestamp);
        assertEq(rate, 0);
        (uint128 remaining,) = pair.totalBorrow();
        assertEq(remaining, debt - repaid);
        vm.prank(address(core));
        vm.expectRevert("vault offline");
        zero.checkpointForRecovery(pair);
        vm.clearMockedCalls();

        // A checkpoint already recorded this block cannot be overwritten with a new share price.
        (,, uint128 staleShares) = pair.currentRateInfo();
        vm.mockCall(vault, abi.encodeCall(IERC4626.convertToShares, (1e18)), abi.encode(uint256(staleShares) + 1));
        vm.prank(address(core));
        vm.expectRevert("stale share baseline");
        zero.checkpointForRecovery(pair);
        vm.clearMockedCalls();

        _recover(pair);
    }

    function _recover(IResupplyPair pair) internal {
        (uint128 remaining,) = pair.totalBorrow();
        IVoter.Action[] memory recovery = new IVoter.Action[](2);
        recovery[0] = IVoter.Action(address(zero), abi.encodeCall(zero.checkpointForRecovery, (pair)));
        recovery[1] = IVoter.Action(address(pair), abi.encodeCall(pair.setRateCalculator, (NORMAL, false)));
        _pass(recovery);
        (uint64 restart,, uint128 baseline) = pair.currentRateInfo();
        assertEq(restart, block.timestamp);
        address vault = pair.collateral();
        assertEq(baseline, IERC4626(vault).convertToShares(1e18));
        (uint128 restoredDebt,) = pair.totalBorrow();
        assertEq(restoredDebt, remaining);

        skip(1 hours);
        vm.prank(address(pair));
        (uint64 expectedRate,) = IRateCalculator(NORMAL).getNewRate(vault, 1 hours, baseline);
        (uint256 interest,,,) = pair.addInterest(false);
        assertGt(interest, 0);
        assertEq(interest, uint256(remaining) * expectedRate * 1 hours / 1e18);
    }
}
