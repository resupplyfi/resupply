// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { DeployGuardianSoftPause } from "script/actions/DeployGuardianSoftPause.s.sol";
import { AllowGuardianSoftPause } from "script/proposals/AllowGuardianSoftPause.s.sol";
import { Protocol } from "src/Constants.sol";
import { GuardianUpgradeable } from "src/dao/operators/GuardianUpgradeable.sol";
import { ICore } from "src/interfaces/ICore.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IRewards } from "src/interfaces/IRewards.sol";
import { IVoter } from "src/interfaces/IVoter.sol";
import { BaseProposalTest } from "test/integration/proposals/BaseProposalTest.sol";

contract AllowGuardianSoftPauseTest is BaseProposalTest {
    GuardianUpgradeable public constant GUARDIAN = GuardianUpgradeable(Protocol.OPERATOR_GUARDIAN_PROXY);

    AllowGuardianSoftPause public script;
    address public guardian;

    function setUp() public override {
        // Exercise the rollout from the deployed Guardian, even after it lands.
        vm.createSelectFork(vm.envString("MAINNET_URL"), 26_668_916);
        pairs = registry.getAllPairAddresses();
        vm.setEnv("WALLET_TYPE", "local");
        vm.setEnv("SAFE_PROPOSER_PRIVATE_KEY", vm.toString(bytes32(uint256(1))));
        new DeployGuardianSoftPause().run();
        script = new AllowGuardianSoftPause();
        guardian = GUARDIAN.guardian();
    }

    function test_RejectsMissingHook() public {
        vm.etch(Protocol.SOFT_PAUSE_AUTH_HOOK, hex"");
        vm.expectRevert("deploy hook first");
        script.buildProposalCalldata();
    }

    function test_RejectsWrongHookCode() public {
        vm.etch(Protocol.SOFT_PAUSE_AUTH_HOOK, Protocol.OPERATOR_UPGRADE.code);
        vm.expectRevert("wrong hook bytecode");
        script.buildProposalCalldata();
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
                    IResupplyPair.setBorrowLimit.selector, // permission selector
                    true, // authorized
                    Protocol.SOFT_PAUSE_AUTH_HOOK // auth hook
                )
            ),
            "action calldata"
        );
    }

    function test_ProposalAllowsGuardianToSoftPauseAllPairs() public {
        address livePair = _livePair();
        assertFalse(GUARDIAN.viewPermissions().softPausePair, "sanity: permission enabled before proposal");
        vm.prank(guardian);
        vm.expectRevert("!authorized");
        GUARDIAN.softPausePair(livePair);

        _passProposal();

        assertTrue(GUARDIAN.viewPermissions().softPausePair, "permission not granted");
        for (uint256 i = 0; i < pairs.length; i++) {
            IResupplyPair pair = IResupplyPair(pairs[i]);
            bool paused = pair.borrowLimit() == 0;
            vm.prank(guardian);
            if (paused) {
                vm.expectRevert("pair is paused");
                GUARDIAN.softPausePair(pairs[i]);
                continue;
            }
            GUARDIAN.softPausePair(pairs[i]);
            assertEq(pair.borrowLimit(), 1, "pair not soft paused");
        }
    }

    function test_SoftPauseKeepsEmissionsAndHardPauseStopsThem() public {
        _passProposal();
        IResupplyPair pair = IResupplyPair(_livePair());
        IRewards pairEmissions = IRewards(rewardHandler.pairEmissions());

        vm.prank(guardian);
        GUARDIAN.softPausePair(address(pair));
        _distributeNextEpoch(pair);
        assertGt(pairEmissions.balanceOf(address(pair)), 0, "soft pause cut emissions");

        // A soft paused pair can still be fully paused
        vm.prank(guardian);
        GUARDIAN.pausePair(address(pair));
        assertEq(pair.borrowLimit(), 0, "pair not fully paused");
        _distributeNextEpoch(pair);
        assertEq(pairEmissions.balanceOf(address(pair)), 0, "full pause kept emissions");

        // Unpausing returns to the soft pause, not to the original limit
        vm.prank(address(core));
        pair.unpause();
        assertEq(pair.borrowLimit(), 1, "unpause lifted the soft pause");
    }

    function test_HookLimitsGuardianToSoftPause() public {
        _passProposal();
        address pair = _livePair();
        address pausedPair = _pausedPair();

        // Any implementation behind the Guardian proxy can only set 1 wei on a pair that is not fully paused
        vm.startPrank(address(GUARDIAN));
        vm.expectRevert("Auth PreHook Failed");
        core.execute(pair, abi.encodeCall(IResupplyPair.setBorrowLimit, (2)));
        vm.expectRevert("Auth PreHook Failed");
        core.execute(pair, abi.encodeCall(IResupplyPair.setBorrowLimit, (type(uint128).max)));
        vm.expectRevert("Auth PreHook Failed");
        core.execute(pausedPair, abi.encodeCall(IResupplyPair.setBorrowLimit, (1)));

        core.execute(pair, abi.encodeCall(IResupplyPair.setBorrowLimit, (1)));
        vm.stopPrank();
        assertEq(IResupplyPair(pair).borrowLimit(), 1);
    }

    function _passProposal() internal {
        uint256 proposalId = createProposal(script.buildProposalCalldata());
        simulatePassingVote(proposalId);
        executeProposal(proposalId);
    }

    /// @dev Pair emission weights are set when a pair's fees are withdrawn, once per epoch
    function _distributeNextEpoch(IResupplyPair pair) internal {
        skip(core.epochLength());
        feeDepositController.distribute();
        pair.withdrawFees();
    }

    function _livePair() internal view returns (address) {
        for (uint256 i = 0; i < pairs.length; i++) {
            if (IResupplyPair(pairs[i]).borrowLimit() > 1) return pairs[i];
        }
        revert("no live pair");
    }

    function _pausedPair() internal view returns (address) {
        for (uint256 i = 0; i < pairs.length; i++) {
            if (IResupplyPair(pairs[i]).borrowLimit() == 0) return pairs[i];
        }
        revert("no paused pair");
    }
}
