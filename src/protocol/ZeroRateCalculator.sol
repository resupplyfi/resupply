// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { Protocol } from "src/Constants.sol";
import { IAuthHook } from "src/interfaces/IAuthHook.sol";
import { IERC4626 } from "src/interfaces/IERC4626.sol";
import { IRateCalculator } from "src/interfaces/IRateCalculator.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IResupplyRegistry } from "src/interfaces/IResupplyRegistry.sol";

/// @notice Operators authorized by Core may switch paused, registered pairs to this calculator at 0% interest.
contract ZeroRateCalculator is IRateCalculator, IAuthHook {
    string public constant name = "ZeroRateCalculator";
    uint256 private constant MIN_QUOTE_GAS = 300_000;

    modifier onlyCore() {
        require(msg.sender == Protocol.CORE, "!core");
        _;
    }

    function version() external pure returns (uint256, uint256, uint256) {
        return (1, 0, 0);
    }

    function preHook(address, address target, bytes calldata data) external view returns (bool) {
        IResupplyPair pair = IResupplyPair(target);
        bytes memory allowedCall = abi.encodeCall(
            IResupplyPair.setRateCalculator,
            (address(this), false)
        );

        return keccak256(data) == keccak256(allowedCall)
            && IResupplyRegistry(Protocol.REGISTRY).pairsByName(pair.name()) == target
            && pair.borrowLimit() == 0;
    }

    // Keep the emergency switch independent of accrual. Anyone can checkpoint the pair afterward.
    function postHook(bytes calldata, address, address, bytes calldata) external pure returns (bool) {
        return true;
    }

    function getNewRate(address vault, uint256, uint256 previousShares) external view returns (uint64, uint128) {
        // Reserve gas for repayment if the vault consumes its entire quote budget.
        uint256 quoteGas = gasleft() / 2;
        try this.liveShares{gas: quoteGas}(vault) returns (uint128 shares) {
            return (0, shares);
        } catch {
            // An underfunded quote could lock in a stale baseline for the rest of the block.
            require(quoteGas >= MIN_QUOTE_GAS, "insufficient gas for quote");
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
