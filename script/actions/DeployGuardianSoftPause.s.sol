// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { console } from "forge-std/console.sol";
import { BaseAction } from "script/actions/dependencies/BaseAction.sol";
import { CreateXHelper } from "script/utils/CreateXHelper.sol";
import { SafeHelper } from "script/utils/SafeHelper.sol";
import { Protocol } from "src/Constants.sol";
import { SoftPauseAuthHook } from "src/dao/auth/SoftPauseAuthHook.sol";
import { GuardianUpgradeable } from "src/dao/operators/GuardianUpgradeable.sol";
import { IUpgradeOperator } from "src/interfaces/IUpgradeOperator.sol";

contract DeployGuardianSoftPause is SafeHelper, CreateXHelper, BaseAction {
    address public constant deployer = Protocol.DEPLOYER;

    address public hook;
    address public guardianImplementation;

    function run() public isBatch(deployer) {
        deployMode = DeployMode.FORK;

        buildBatch();
        console.log("Soft pause auth hook:", hook);
        console.log("Guardian implementation:", guardianImplementation);

        if (deployMode == DeployMode.PRODUCTION) executeBatch(true);
    }

    function buildBatch() internal {
        // 1. Deploy the hook that limits the Guardian's setBorrowLimit permission to 1 wei
        hook = _deploy("SoftPauseAuthHook", type(SoftPauseAuthHook).creationCode);
        require(hook == Protocol.SOFT_PAUSE_AUTH_HOOK, "unexpected hook address");

        // 2. Deploy the Guardian implementation and upgrade the proxy
        guardianImplementation = _deploy(
            "GuardianUpgradeable softPausePair",
            type(GuardianUpgradeable).creationCode
        );
        addToBatch(
            Protocol.OPERATOR_UPGRADE,
            abi.encodeWithSelector(
                IUpgradeOperator.upgradeToAndCall.selector,
                Protocol.OPERATOR_GUARDIAN_PROXY, // proxy
                guardianImplementation, // implementation
                "" // no initializer call
            )
        );

        require(getTotalBatches() == 1, "batch split across transactions");
    }

    function _deploy(string memory saltId, bytes memory initCode) internal returns (address deployed) {
        // Permissioned CreateX salt: deployer, no cross-chain protection, then an identifier
        bytes32 salt = bytes32(abi.encodePacked(deployer, bytes1(0x00), bytes11(keccak256(bytes(saltId)))));
        addToBatch(address(createXFactory), encodeCREATE3Deployment(salt, initCode));
        deployed = computeCreate3AddressFromSaltPreimage(salt, deployer, true, false);
        require(deployed.code.length > 0, "deployment failed");
    }
}
