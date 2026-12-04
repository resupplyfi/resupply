// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { Protocol } from "src/Constants.sol";
import { IAuthHook } from "src/interfaces/IAuthHook.sol";
import { IERC4626 } from "src/interfaces/IERC4626.sol";
import { IRateCalculator } from "src/interfaces/IRateCalculator.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IResupplyRegistry } from "src/interfaces/IResupplyRegistry.sol";

/// @notice The Guardian may switch a paused, registered pair to this calculator at 0% interest.
contract ZeroRateCalculator is IRateCalculator, IAuthHook {
    string public constant name = "ZeroRateCalculator";

    modifier onlyCore() {
        require(msg.sender == Protocol.CORE, "!core");
        _;
    }

    function version() external pure returns (uint256, uint256, uint256) {
        return (1, 0, 0);
    }

    function preHook(address operator, address target, bytes calldata data) external view returns (bool) {
        IResupplyPair pair = IResupplyPair(target);
        return operator == Protocol.OPERATOR_GUARDIAN_PROXY
            && keccak256(data) == keccak256(abi.encodeCall(IResupplyPair.setRateCalculator, (address(this), false)))
            && IResupplyRegistry(Protocol.REGISTRY).pairsByName(pair.name()) == target
            && pair.borrowLimit() == 0;
    }

    function postHook(bytes calldata, address, address target, bytes calldata) external onlyCore returns (bool) {
        // Settle the unbooked interval at zero immediately after the switch.
        IResupplyPair(target).addInterest(false);
        return true;
    }

    function getNewRate(address vault, uint256, uint256 previousShares) external view returns (uint64, uint128) {
        // A failed vault quote must not block repayment. Reserve gas to return the previous baseline.
        try this.liveShares{gas: gasleft() / 2}(vault) returns (uint128 shares) {
            return (0, shares);
        } catch {
            return (0, SafeCast.toUint128(previousShares));
        }
    }

    function liveShares(address vault) public view returns (uint128 shares) {
        shares = SafeCast.toUint128(IERC4626(vault).convertToShares(1e18));
        require(shares != 0, "invalid share baseline");
    }

    /// @notice Governance calls this immediately before restoring the normal calculator in the same proposal.
    function checkpointForRecovery(IResupplyPair pair) external onlyCore {
        require(pair.rateCalculator() == address(this), "not in zero mode");
        pair.addInterest(false);
        (uint64 timestamp,, uint128 shares) = pair.currentRateInfo();
        require(timestamp == block.timestamp && shares == liveShares(pair.collateral()), "stale share baseline");
    }
}
