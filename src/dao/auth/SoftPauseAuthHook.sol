// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { IAuthHook } from "src/interfaces/IAuthHook.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";

/// @notice Limits an operator's setBorrowLimit permission to the 1 wei soft pause, whatever the operator's code.
contract SoftPauseAuthHook is IAuthHook {
    uint256 public constant SOFT_PAUSE_BORROW_LIMIT = 1;

    function preHook(address, address target, bytes calldata data) external view returns (bool) {
        // A fully paused pair stays paused: 1 wei would restart its emissions
        return keccak256(data) == keccak256(abi.encodeCall(IResupplyPair.setBorrowLimit, (SOFT_PAUSE_BORROW_LIMIT)))
            && IResupplyPair(target).borrowLimit() != 0;
    }

    function postHook(bytes memory, address, address, bytes calldata) external pure returns (bool) {
        return true;
    }
}
