// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { initialKeeperConfig } from "script/actions/UpgradeRedemptionOperator.s.sol";
import { Setup } from "test/integration/Setup.sol";
import { RedemptionOperator } from "src/dao/operators/RedemptionOperator.sol";
import { IRedemptionOperatorKeeper as IKeeper } from "src/interfaces/IRedemptionOperatorKeeper.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IResupplyRegistry } from "src/interfaces/IResupplyRegistry.sol";
import { IRedemptionHandler } from "src/interfaces/IRedemptionHandler.sol";
import { IERC4626 } from "src/interfaces/IERC4626.sol";
import { ICurveExchange } from "src/interfaces/curve/ICurveExchange.sol";
import { IChainlinkOracle } from "src/interfaces/chainlink/IChainlinkOracle.sol";
import { Bytes } from "@openzeppelin/contracts/utils/Bytes.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC3156FlashLender } from "@openzeppelin/contracts/interfaces/IERC3156FlashLender.sol";
import { Upgrades } from "@openzeppelin/foundry-upgrades/Upgrades.sol";
import { Options } from "@openzeppelin/foundry-upgrades/Options.sol";
import { Protocol, Mainnet } from "src/Constants.sol";
import { RedemptionPairMock, RedemptionVaultMock } from "test/integration/RedemptionOperator.t.sol";

/// @dev Identity deposit and redemption isolate the effect of trade size on the pool quote.
/// Profit peaks at 700 crvUSD for a 70,000 crvUSD loan, between two default sizes.
contract KeeperMarketMock {
    function previewDeposit(uint256 assets) external pure returns (uint256) {
        return assets;
    }

    function get_dy(int128, int128, uint256 dx) external pure returns (uint256) {
        uint256 gross = dx * 102 / 100;
        uint256 loss = dx * dx / 7_000_000e18;
        return gross > loss ? gross - loss : 0;
    }

    function previewRedeem(address, uint256 amount) external pure returns (uint256, uint256, uint256) {
        return (amount, amount, 0);
    }
}

/// @dev Uses all the gas it is given.
contract GasBurningHandlerMock {
    function previewRedeem(address, uint256) external view returns (uint256, uint256, uint256) {
        while (gasleft() > 0) { }
        return (0, 0, 0);
    }
}

contract RedemptionOperatorCheckerTest is Setup {
    uint256 internal constant FORK_BLOCK = 25_726_592;
    uint8 internal constant ROUTE_CRVUSD_TO_CRVUSD = 1;
    uint8 internal constant ROUTE_CRVUSD_TO_FRXUSD = 2;

    RedemptionOperator public operator;
    address public bot = address(0xB0B);

    function setUp() public override {
        super.setUp();
        vm.createSelectFork(vm.envString("MAINNET_URL"), FORK_BLOCK);

        address[] memory callers = new address[](1);
        callers[0] = bot;
        Options memory options;
        options.unsafeSkipAllChecks = true;
        address proxy = Upgrades.deployUUPSProxy("RedemptionOperator.sol:RedemptionOperator", abi.encodeCall(RedemptionOperator.initialize, (Protocol.DEPLOYER, callers)), options);
        operator = RedemptionOperator(proxy);

        vm.prank(address(core));
        registry.setAddress("REDEMPTION_OPERATOR", proxy);
        vm.fee(0);
        vm.txGasPrice(1); // A fee-aware read at 1 wei.
    }

    // Configuration

    function test_SetKeeperConfig_StoresConfigAndEmits() public {
        IKeeper.KeeperConfig memory config = _config(1e18);
        vm.expectEmit(address(operator));
        emit RedemptionOperator.KeeperConfigSet(config.minProfit, config.executionGas, config.maxGasShareBps, config.sizes);
        vm.prank(Protocol.DEPLOYER);
        operator.setKeeperConfig(config);
        assertEq(abi.encode(operator.keeperConfig()), abi.encode(config));

        // Core, as owner, can also set it.
        config.minProfit = 2e18;
        vm.prank(address(core));
        operator.setKeeperConfig(config);
        assertEq(operator.keeperConfig().minProfit, 2e18);
    }

    function test_SetKeeperConfig_Restricted() public {
        vm.prank(bot);
        vm.expectRevert("!authorized");
        operator.setKeeperConfig(_config(1e18));
    }

    function test_SetKeeperConfig_Validates() public {
        vm.startPrank(Protocol.DEPLOYER);
        vm.expectRevert("invalid min profit");
        operator.setKeeperConfig(_config(0));

        IKeeper.KeeperConfig memory config = _config(1e18);
        config.maxGasShareBps = 10_001;
        vm.expectRevert("invalid gas share");
        operator.setKeeperConfig(config);

        config = _config(1e18);
        config.executionGas = 0;
        vm.expectRevert("invalid execution gas");
        operator.setKeeperConfig(config);

        config.maxGasShareBps = 0;
        operator.setKeeperConfig(config);
        vm.stopPrank();
    }

    function test_SetKeeperConfig_ValidatesDefaultSizes() public {
        IKeeper.KeeperConfig memory config = _config(1e18);
        vm.startPrank(Protocol.DEPLOYER);
        config.sizes = new uint128[](0);
        vm.expectRevert("invalid size count");
        operator.setKeeperConfig(config);

        config.sizes = new uint128[](10);
        vm.expectRevert("invalid size count");
        operator.setKeeperConfig(config);

        config.sizes = new uint128[](1);
        vm.expectRevert("invalid size");
        operator.setKeeperConfig(config);
        vm.stopPrank();
    }

    function test_Checker_RequiresConfiguredPolicy() public view {
        (bool ready, bytes memory payload, uint256 cap, IKeeper.KeeperState state, bool incomplete, uint256 profit) = operator.checker();
        assertFalse(ready);
        assertEq(payload.length, 0);
        assertEq(cap, 0);
        assertTrue(state == IKeeper.KeeperState.NotConfigured);
        assertFalse(incomplete);
        assertEq(profit, 0);

        uint128[] memory sizes = new uint128[](1);
        sizes[0] = 10_000e18;
        (ready,,, state,,) = operator.checkerForSizes(sizes);
        assertFalse(ready);
        assertTrue(state == IKeeper.KeeperState.NotConfigured);
    }

    // Size selection

    function test_Checker_QuotesAllDefaultsAndSelectsTheBest() public {
        address pair = _mockMarket(1)[0];
        _configure(_configNoGasCap(1e18));
        uint128[8] memory sizes = [uint128(7500e18), 12_500e18, 17_500e18, 30_000e18, 40_000e18, 60_000e18, 120_000e18, 240_000e18];
        for (uint256 i = 0; i < sizes.length; i++) {
            vm.expectCall(operator.sCrvUsd(), abi.encodeCall(IERC4626.previewDeposit, (sizes[i])), 1);
        }

        (bool ready, bytes memory payload, uint256 cap, IKeeper.KeeperState state, bool incomplete, uint256 profit) = operator.checker();
        assertTrue(ready);
        assertTrue(state == IKeeper.KeeperState.Ready);
        assertFalse(incomplete);
        assertEq(payload, abi.encodeCall(IKeeper.execute, (pair, ROUTE_CRVUSD_TO_CRVUSD, 60_000e18, 1e18, cap, 0)));
        assertApproxEqAbs(profit, 685.71e18, 0.01e18);
    }

    function test_Checker_FollowsManagerGridUpdates() public {
        _mockMarket(1);
        IKeeper.KeeperConfig memory config = _configNoGasCap(1e18);
        _configure(config);
        (,,,,, uint256 original) = operator.checker();

        uint128[] memory oldSizes = config.sizes;
        config.sizes = new uint128[](1);
        config.sizes[0] = 70_000e18;
        _configure(config);

        (,,,,, uint256 updated) = operator.checker();
        (,,,,, uint256 custom) = operator.checkerForSizes(oldSizes);
        assertEq(updated, 700e18);
        assertGt(updated, original);
        assertEq(custom, original);
    }

    function test_CheckerForSizes_QuotesOnlySuppliedSizesWithoutChangingDefaults() public {
        address pair = _mockMarket(1)[0];
        _configure(_configNoGasCap(1e18));
        // Unsorted inputs, including a size below the pair's minimum.
        uint128[] memory sizes = new uint128[](3);
        sizes[0] = 20_000e18;
        sizes[1] = 50e18;
        sizes[2] = 30_000e18;
        (bool ready, bytes memory payload, uint256 cap,, bool incomplete, uint256 profit) = operator.checkerForSizes(sizes);
        assertTrue(ready);
        assertFalse(incomplete);
        assertEq(payload, abi.encodeCall(IKeeper.execute, (pair, ROUTE_CRVUSD_TO_CRVUSD, 30_000e18, 1e18, cap, 0)));

        sizes[1] = 70_000e18;
        (,,,,, uint256 customProfit) = operator.checkerForSizes(sizes);
        (,,,,, uint256 defaultProfit) = operator.checker();
        assertEq(customProfit, 700e18);
        assertGt(defaultProfit, profit);
        assertLt(defaultProfit, customProfit);
    }

    function test_CheckerForSizes_ValidatesInput() public {
        vm.expectRevert("invalid size count");
        operator.checkerForSizes(new uint128[](0));
        vm.expectRevert("invalid size count");
        operator.checkerForSizes(new uint128[](17));
        vm.expectRevert("invalid size");
        operator.checkerForSizes(new uint128[](1));
    }

    function test_CheckerForSizes_SharesProfitAndGasChecks() public {
        _mockMarket(1);
        _configure(_config(690e18));
        _mockEthUsd(2000e8, block.timestamp);
        uint128[] memory sizes = new uint128[](1);
        sizes[0] = 10_000e18;
        (bool ready,,, IKeeper.KeeperState state,, uint256 profit) = operator.checkerForSizes(sizes);
        assertFalse(ready);
        assertTrue(state == IKeeper.KeeperState.BelowMinProfit);
        assertGt(profit, 0);

        sizes[0] = 70_000e18;
        vm.txGasPrice(0);
        (ready,,, state,, profit) = operator.checkerForSizes(sizes);
        assertFalse(ready);
        assertTrue(state == IKeeper.KeeperState.GasPriceNotSet);
        assertEq(profit, 700e18);
    }

    // Search coverage

    function test_Checker_SkipsEmptyPairsAndKeepsHealthyQuotes() public {
        address[] memory pairs = _mockMarket(3);
        address handler = registry.redemptionHandler();
        vm.mockCall(pairs[0], abi.encodeCall(IResupplyPair.totalBorrow, ()), abi.encode(uint128(0), uint128(0)));
        vm.expectCall(handler, abi.encodeWithSelector(IRedemptionHandler.previewRedeem.selector, pairs[0]), 0);
        bytes memory failing = abi.encodeWithSelector(IRedemptionHandler.previewRedeem.selector, pairs[1]);
        vm.mockCallRevert(handler, failing, "");
        vm.expectCall(handler, failing, 8);
        _configure(_configNoGasCap(1e18));

        (bool ready, bytes memory payload, uint256 cap, IKeeper.KeeperState state, bool incomplete,) = operator.checker();
        assertTrue(ready);
        assertTrue(state == IKeeper.KeeperState.Ready);
        assertTrue(incomplete);
        assertEq(payload, abi.encodeCall(IKeeper.execute, (pairs[2], ROUTE_CRVUSD_TO_CRVUSD, 60_000e18, 1e18, cap, 0)));
    }

    function test_CheckerForSizes_RetriesTheSamePairAfterAFailedPreview() public {
        address pair = _mockMarket(1)[0];
        _configure(_configNoGasCap(1e18));
        uint128[] memory sizes = new uint128[](2);
        sizes[0] = 80_000e18;
        sizes[1] = 70_000e18;
        uint256 amount = ICurveExchange(operator.reusdScrvPool()).get_dy(1, 0, sizes[0]);
        vm.mockCallRevert(registry.redemptionHandler(), abi.encodeCall(IRedemptionHandler.previewRedeem, (pair, amount)), "");

        (bool ready,,,, bool incomplete, uint256 profit) = operator.checkerForSizes(sizes);
        assertTrue(ready);
        assertTrue(incomplete);
        assertEq(profit, 700e18);
    }

    function test_Checker_DistinguishesNoProfitFromFailedPreviews() public {
        _mockMarket(1);
        _configure(_configNoGasCap(1e18));
        vm.mockCall(operator.crvUsdFlashLender(), abi.encodeWithSelector(IERC3156FlashLender.flashFee.selector), abi.encode(1000e18));
        (bool ready,,, IKeeper.KeeperState state, bool incomplete, uint256 profit) = operator.checker();
        assertFalse(ready);
        assertTrue(state == IKeeper.KeeperState.NoOpportunity);
        assertFalse(incomplete);
        assertEq(profit, 0);

        vm.mockCallRevert(registry.redemptionHandler(), abi.encodeWithSelector(IRedemptionHandler.previewRedeem.selector), "");
        (ready,,, state, incomplete, profit) = operator.checker();
        assertFalse(ready);
        assertTrue(state == IKeeper.KeeperState.SearchFailed);
        assertTrue(incomplete);
        assertEq(profit, 0);
    }

    function test_Checker_RevertsWhenAPreviewRunsOutOfGas() public {
        _mockMarket(1);
        vm.etch(registry.redemptionHandler(), address(new GasBurningHandlerMock()).code);
        _configure(_configNoGasCap(1e18));
        vm.expectRevert("out of gas");
        operator.checker{ gas: 50_000_000 }();
    }

    function test_Checker_RevertsWithTooLittleGas() public {
        _configure(_config(1e15));
        (bool success,) = address(operator).staticcall{ gas: 5_000_000 }(abi.encodeCall(IKeeper.checker, ()));
        assertFalse(success);
    }

    function test_Checker_QuotesEveryRouteIndependently() public {
        // Make the crvUSD to frxUSD route win on the fork.
        _configure(_configNoGasCap(1e15));
        bytes memory swap = abi.encodeWithSelector(ICurveExchange.get_dy.selector, operator.crvUsdIndexFrxPool(), operator.frxUsdIndexFrxPool());
        vm.mockCall(operator.crvUsdFrxUsdPool(), swap, abi.encode(9000e18));

        // Both other routes must still be quoted at the same notional.
        vm.expectCall(operator.sCrvUsd(), abi.encodeCall(IERC4626.previewDeposit, (7500e18)));
        vm.expectCall(operator.frxUsdCustodian(), abi.encodeCall(IERC4626.previewDeposit, (7500e6)));
        (bool ready, bytes memory payload,,,,) = operator.checker();
        assertTrue(ready);
        (, uint8 route, uint256 amount,,,) = abi.decode(Bytes.slice(payload, 4), (address, uint8, uint256, uint256, uint256, uint256));
        assertEq(route, ROUTE_CRVUSD_TO_FRXUSD);
        assertEq(amount, 7500e18);
    }

    // Profit and gas policy

    function test_Checker_ReportsProfitBelowMinimum() public {
        _mockMarket(1);
        _configure(_config(690e18));
        (bool ready, bytes memory payload,, IKeeper.KeeperState state,, uint256 profit) = operator.checker();
        assertFalse(ready);
        assertEq(payload.length, 0);
        assertTrue(state == IKeeper.KeeperState.BelowMinProfit);
        assertApproxEqAbs(profit, 685.71e18, 0.01e18);
    }

    function test_Checker_GasCapFromExpectedProfit() public {
        address pair = _mockMarket(1)[0];
        _configure(_config(1e18));
        _mockEthUsd(2000e8, block.timestamp);
        (bool ready, bytes memory payload, uint256 cap, IKeeper.KeeperState state,, uint256 profit) = operator.checker();
        assertTrue(ready);

        // The gas budget is also the minimum realized profit when it exceeds the floor.
        uint256 budget = profit / 2;
        assertEq(cap, budget * 1e8 / 2000e8 / 1_600_000);
        assertEq(payload, abi.encodeCall(IKeeper.execute, (pair, ROUTE_CRVUSD_TO_CRVUSD, 60_000e18, budget, cap, 0)));

        vm.txGasPrice(cap);
        (ready,,,,,) = operator.checker();
        assertTrue(ready);

        vm.txGasPrice(cap + 1);
        (ready, payload, cap, state,, profit) = operator.checker();
        assertFalse(ready);
        assertEq(payload.length, 0);
        assertTrue(state == IKeeper.KeeperState.GasPriceTooHigh);
        assertEq(cap + 1, tx.gasprice);
        assertEq(profit / 2, budget);
    }

    function test_Checker_MinProfitFloorWhenGasBudgetIsSmall() public {
        address pair = _mockMarket(1)[0];
        _configure(_config(600e18));
        _mockEthUsd(2000e8, block.timestamp);
        (, bytes memory payload, uint256 cap,,,) = operator.checker();
        assertEq(payload, abi.encodeCall(IKeeper.execute, (pair, ROUTE_CRVUSD_TO_CRVUSD, 60_000e18, 600e18, cap, 0)));
    }

    function test_Checker_RequiresGasPriceAndFreshFeedOnlyWhenCapped() public {
        _mockMarket(1);
        _configure(_config(1e18));
        _mockEthUsd(2000e8, block.timestamp);
        vm.txGasPrice(0);
        (bool ready, bytes memory payload, uint256 cap, IKeeper.KeeperState state,,) = operator.checker();
        assertFalse(ready);
        assertEq(payload.length, 0);
        assertGt(cap, 0);
        assertTrue(state == IKeeper.KeeperState.GasPriceNotSet);

        _mockEthUsd(2000e8, block.timestamp - 1 days - 1);
        _assertPriceUnavailable();
        _mockEthUsd(2000e8, block.timestamp + 1);
        _assertPriceUnavailable();
        _mockEthUsd(0, block.timestamp);
        _assertPriceUnavailable();
        vm.mockCallRevert(operator.ethUsdFeed(), abi.encodeCall(IChainlinkOracle.latestRoundData, ()), "");
        _assertPriceUnavailable();

        _configure(_configNoGasCap(1e18));
        (ready,, cap, state,,) = operator.checker();
        assertTrue(ready);
        assertTrue(state == IKeeper.KeeperState.Ready);
        assertEq(cap, type(uint256).max);
    }

    // Execution

    function test_Checker_PayloadExecutesOnFork() public {
        _configure(_config(1e15));
        (bool ready, bytes memory payload, uint256 cap,,, uint256 profit) = operator.checker();
        assertTrue(ready, "fork block has an opportunity");
        vm.txGasPrice(cap);

        uint256 treasuryBefore = IERC20(operator.crvUsd()).balanceOf(operator.treasury());
        vm.prank(bot);
        (bool success, bytes memory result) = address(operator).call(payload);
        assertTrue(success, "payload executes");
        assertEq(abi.decode(result, (uint256)), profit);
        assertEq(IERC20(operator.crvUsd()).balanceOf(operator.treasury()) - treasuryBefore, profit);
        assertEq(operator.executionCount(), 1);

        // A second keeper sending the same payload fails before borrowing.
        vm.prank(bot);
        uint256 gasBefore = gasleft();
        (success, result) = address(operator).call(payload);
        assertFalse(success);
        assertEq(result, abi.encodeWithSignature("Error(string)", "stale quote"));
        assertLt(gasBefore - gasleft(), 50_000, "stale payload fails cheaply");
    }

    function test_Execute_RejectsGasPriceAboveQuote() public {
        _configure(_config(1e15));
        (bool canExec, bytes memory payload, uint256 maxGasPrice,,,) = operator.checker();
        assertTrue(canExec);

        vm.txGasPrice(maxGasPrice + 1);
        vm.prank(bot);
        (bool success, bytes memory result) = address(operator).call(payload);
        assertFalse(success);
        assertEq(result, abi.encodeWithSignature("Error(string)", "gas price too high"));
    }

    function test_Execute_Restricted() public {
        vm.expectRevert("caller !approved");
        operator.execute(address(1), ROUTE_CRVUSD_TO_CRVUSD, 1, 1, type(uint256).max, 0);
    }

    function test_Execute_CustomQuoteInvalidatesDefaultQuote() public {
        _configure(_config(1e15));
        (bool ready, bytes memory payload,,,,) = operator.checker();
        assertTrue(ready);
        uint128[] memory sizes = new uint128[](1);
        sizes[0] = 5000e18;
        (bool customReady, bytes memory customPayload,,,,) = operator.checkerForSizes(sizes);
        assertTrue(customReady);

        vm.prank(bot);
        (bool customSuccess,) = address(operator).call(customPayload);
        assertTrue(customSuccess);
        assertEq(operator.executionCount(), 1);

        vm.prank(bot);
        (bool success, bytes memory result) = address(operator).call(payload);
        assertFalse(success);
        assertEq(result, abi.encodeWithSignature("Error(string)", "stale quote"));
    }

    // Fork comparisons and read budgets

    function test_CheckerForSizes_MatchesBestSingleSizeOnFork() public {
        _configure(_config(1e15));
        uint128[] memory sizes = new uint128[](16);
        for (uint128 i = 0; i < sizes.length; i++) {
            sizes[i] = (i + 1) * 5000e18;
        }
        uint256 beforeGas = gasleft();
        (bool ready,,,,, uint256 profit) = operator.checkerForSizes{ gas: 50_000_000 }(sizes);
        emit log_named_uint("16-size checker gas", beforeGas - gasleft());
        assertTrue(ready);

        uint256 best;
        uint128[] memory single = new uint128[](1);
        for (uint256 i = 0; i < sizes.length; i++) {
            single[0] = sizes[i];
            (,,,,, uint256 quoted) = operator.checkerForSizes(single);
            if (quoted > best) best = quoted;
        }
        assertGt(best, 0);
        assertEq(profit, best);
    }

    function test_Checker_GasWithTwiceThePairs() public {
        address[] memory pairs = registry.getAllPairAddresses();
        address[] memory doubled = new address[](pairs.length * 2);
        for (uint256 i = 0; i < pairs.length; i++) {
            doubled[i] = pairs[i];
            doubled[i + pairs.length] = pairs[i];
        }
        vm.mockCall(address(registry), abi.encodeCall(IResupplyRegistry.getAllPairAddresses, ()), abi.encode(doubled));
        _configure(_config(1e15));

        uint256 gasBefore = gasleft();
        (bool ready,,,,,) = operator.checker{ gas: 50_000_000 }();
        emit log_named_uint("checker gas, twice the pairs", gasBefore - gasleft());
        assertTrue(ready);
    }

    // Helpers

    function _config(uint128 minProfit) internal pure returns (IKeeper.KeeperConfig memory config) {
        config = initialKeeperConfig();
        config.minProfit = minProfit;
    }

    function _configNoGasCap(uint128 minProfit) internal pure returns (IKeeper.KeeperConfig memory config) {
        config = _config(minProfit);
        config.maxGasShareBps = 0;
    }

    function _configure(IKeeper.KeeperConfig memory config) internal {
        vm.prank(Protocol.DEPLOYER);
        operator.setKeeperConfig(config);
    }

    function _mockEthUsd(int256 answer, uint256 updatedAt) internal {
        vm.mockCall(operator.ethUsdFeed(), abi.encodeCall(IChainlinkOracle.latestRoundData, ()), abi.encode(uint80(1), answer, updatedAt, updatedAt, uint80(1)));
    }

    function _assertPriceUnavailable() internal view {
        (bool ready, bytes memory payload, uint256 cap, IKeeper.KeeperState state,, uint256 profit) = operator.checker();
        assertFalse(ready);
        assertEq(payload.length, 0);
        assertEq(cap, 0);
        assertTrue(state == IKeeper.KeeperState.EthPriceUnavailable);
        assertGt(profit, 0);
    }

    function _mockMarket(uint256 count) internal returns (address[] memory pairs) {
        address market = address(new KeeperMarketMock());
        address vault = address(new RedemptionVaultMock());
        pairs = new address[](count);
        for (uint256 i = 0; i < count; i++) {
            pairs[i] = address(new RedemptionPairMock(Mainnet.CRVUSD_ERC20, vault));
        }

        vm.etch(operator.sCrvUsd(), market.code);
        vm.etch(operator.reusdScrvPool(), market.code);
        vm.mockCall(operator.crvUsdFlashLender(), abi.encodeWithSelector(IERC3156FlashLender.flashFee.selector), abi.encode(0));
        vm.mockCall(operator.crvUsdFlashLender(), abi.encodeWithSelector(IERC3156FlashLender.maxFlashLoan.selector), abi.encode(type(uint256).max));
        vm.mockCall(address(registry), abi.encodeCall(IResupplyRegistry.redemptionHandler, ()), abi.encode(market));
        vm.mockCall(address(registry), abi.encodeCall(IResupplyRegistry.getAllPairAddresses, ()), abi.encode(pairs));
    }
}
