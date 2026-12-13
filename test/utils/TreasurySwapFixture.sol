// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { TreasuryStableDiversification } from "src/dao/TreasuryStableDiversification.sol";
import { ICurveExchange } from "src/interfaces/curve/ICurveExchange.sol";

interface ITreasuryCurvePool is ICurveExchange {
    function balances(uint256 index) external view returns (uint256);
    // forge-lint: disable-next-line(mixed-case-function)
    function stored_rates() external view returns (uint256[] memory);
}

abstract contract TreasurySwapFixture is Test {
    function _balanceSwapPools(TreasuryStableDiversification diversifier) internal {
        for (uint256 i; i < diversifier.targetCount(); ++i) {
            ITreasuryCurvePool pool = ITreasuryCurvePool(diversifier.targets(i).swapPool);
            uint256[] memory rates = pool.stored_rates();

            // Match the value of both reserves, accounting for each vault's share price.
            uint256 value0 = pool.balances(0) * rates[0] / 1e18;
            uint256 value1 = pool.balances(1) * rates[1] / 1e18;
            // Add depth on both sides so the 100 crvUSD trade has negligible price impact.
            uint256 targetValue = Math.max(value0, value1) + 100_000e18;

            uint256[] memory amounts = new uint256[](2);
            for (uint256 j; j < 2; ++j) {
                address coin = pool.coins(j);
                amounts[j] = targetValue * 1e18 / rates[j] - pool.balances(j);
                deal(coin, address(this), amounts[j]);
                IERC20(coin).approve(address(pool), amounts[j]);
            }
            pool.add_liquidity(amounts, 0, address(this));
        }

        // Let Curve's moving averages converge to the new spot prices.
        skip(1 days);
    }
}
