// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { Protocol } from "src/Constants.sol";
import { ZeroRateCalculator } from "src/protocol/ZeroRateCalculator.sol";

contract DeployZeroRateCalculator is Script {
    // Forge's CREATE2 deployer keeps the address independent of the signing account and its nonce.
    bytes32 public constant SALT = keccak256("Resupply.ZeroRateCalculator.v1");

    function run() external returns (address calculator) {
        require(block.chainid == 1, "mainnet only");
        require(Protocol.ZERO_RATE_CALCULATOR.code.length == 0, "zero calculator already deployed");

        vm.broadcast();
        calculator = address(new ZeroRateCalculator{ salt: SALT }());
        require(calculator == Protocol.ZERO_RATE_CALCULATOR, "unexpected address: use the deploy profile");
        console.log("ZeroRateCalculator deployed at", calculator);
    }
}
