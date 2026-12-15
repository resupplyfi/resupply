// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { Setup } from "test/integration/Setup.sol";
import { RedemptionOperator } from "src/dao/operators/RedemptionOperator.sol";
import { IRedemptionOperator } from "src/interfaces/IRedemptionOperator.sol";
import { IRedemptionOperatorKeeper } from "src/interfaces/IRedemptionOperatorKeeper.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IResupplyRegistry } from "src/interfaces/IResupplyRegistry.sol";
import { IRedemptionHandler } from "src/interfaces/IRedemptionHandler.sol";
import { IERC4626 } from "src/interfaces/IERC4626.sol";
import { ICurveExchange } from "src/interfaces/curve/ICurveExchange.sol";
import { IFrxUsd } from "src/interfaces/frax/IFrxUsd.sol";
import { IChainlinkOracle } from "src/interfaces/chainlink/IChainlinkOracle.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC3156FlashLender } from "@openzeppelin/contracts/interfaces/IERC3156FlashLender.sol";
import { Upgrades } from "@openzeppelin/foundry-upgrades/Upgrades.sol";
import { Options } from "@openzeppelin/foundry-upgrades/Options.sol";
import { Protocol, Mainnet } from "src/Constants.sol";
import { RedemptionPairMock, RedemptionVaultMock } from "test/integration/RedemptionOperator.t.sol";

/// @dev reUSD out = 1.02 * dx - dx^2 / depth, so route 1 profit peaks at dx = depth / 100.
contract ConcaveReusdPoolMock {
    uint256 public immutable depth;

    constructor(uint256 _depth) {
        depth = _depth;
    }

    function get_dy(int128, int128, uint256 dx) external view returns (uint256) {
        uint256 gross = dx * 102 / 100;
        uint256 loss = dx * dx / depth;
        return gross > loss ? gross - loss : 0;
    }
}

contract IdentityVaultMock {
    function previewDeposit(uint256 assets) external pure returns (uint256) {
        return assets;
    }
}

/// @dev Charges a per-pair fee that can step up above a redemption size, and reverts for pairs marked as failing.
contract SearchHandlerMock {
    struct Fee {
        uint256 bps;
        uint256 stepAbove;
        uint256 stepBps;
    }

    mapping(address => bool) public failing;
    mapping(address => Fee) internal fees;

    function setFailing(address pair) external {
        failing[pair] = true;
    }

    function setFee(address pair, uint256 bps, uint256 stepAbove, uint256 stepBps) external {
        fees[pair] = Fee(bps, stepAbove, stepBps);
    }

    function previewRedeem(address pair, uint256 amount) external view returns (uint256, uint256, uint256) {
        require(!failing[pair], "preview failed");
        Fee memory fee = fees[pair];
        uint256 bps = fee.stepAbove != 0 && amount > fee.stepAbove ? fee.stepBps : fee.bps;
        return (amount * (10_000 - bps) / 10_000, amount, 0);
    }
}

/// @dev Uses all the gas it is given.
contract GasBurningHandlerMock {
    function previewRedeem(address, uint256) external view returns (uint256, uint256, uint256) {
        while (gasleft() > 0) { }
        return (0, 0, 0);
    }
}

contract EmptyPairMock is RedemptionPairMock {
    constructor(address _underlying, address _collateral) RedemptionPairMock(_underlying, _collateral) { }

    function totalBorrow() external pure override returns (uint128, uint128) {
        return (0, 0);
    }
}

contract RedemptionOperatorCheckerTest is Setup {
    uint256 internal constant FORK_BLOCK = 25_726_592;
    uint8 internal constant ROUTE_CRVUSD_TO_CRVUSD = 1;
    uint8 internal constant ROUTE_CRVUSD_TO_FRXUSD = 2;
    uint8 internal constant ROUTE_USDC_TO_FRXUSD = 3;
    // Peak profit of the synthetic pool is 700 crvUSD at 70,000 crvUSD.
    uint256 internal constant SYNTHETIC_DEPTH = 7_000_000e18;
    // Default gas price for reads, as a keeper would send with `eth_call`.
    uint256 internal constant READ_GAS_PRICE = 1;

    RedemptionOperator public operator;
    IRedemptionOperator public keeper;
    address public bot = address(0xB0B);

    event KeeperConfigSet(uint256 minNotional, uint256 maxNotional, uint256 minProfit, uint256 executionGas, uint256 maxGasShareBps);
    event RedemptionExecuted(address indexed caller, address indexed pair, uint8 indexed routeId, address loanAsset, uint256 loanAmount, uint256 reusdAmount, uint256 profit);

    function setUp() public override {
        super.setUp();
        vm.createSelectFork(vm.envString("MAINNET_URL"), FORK_BLOCK);

        address[] memory callers = new address[](1);
        callers[0] = bot;
        Options memory options;
        options.unsafeSkipAllChecks = true;
        address proxy = Upgrades.deployUUPSProxy("RedemptionOperator.sol:RedemptionOperator", abi.encodeCall(RedemptionOperator.initialize, (Protocol.DEPLOYER, callers)), options);
        operator = RedemptionOperator(proxy);
        keeper = IRedemptionOperator(proxy);

        vm.prank(address(core));
        registry.setAddress("REDEMPTION_OPERATOR", proxy);
        vm.fee(0);
        vm.txGasPrice(READ_GAS_PRICE);
    }

    // Configuration

    function test_SetKeeperConfig_StoresConfigAndEmits() public {
        IRedemptionOperatorKeeper.KeeperConfig memory config = _config(1e18);
        vm.expectEmit(address(operator));
        emit KeeperConfigSet(config.minNotional, config.maxNotional, config.minProfit, config.executionGas, config.maxGasShareBps);
        vm.prank(Protocol.DEPLOYER);
        keeper.setKeeperConfig(config);
        assertEq(abi.encode(keeper.keeperConfig()), abi.encode(config));

        // Core, as owner, can also set it.
        config.minProfit = 2e18;
        vm.prank(address(core));
        keeper.setKeeperConfig(config);
        assertEq(keeper.keeperConfig().minProfit, 2e18);
    }

    function test_SetKeeperConfig_Restricted() public {
        vm.prank(bot);
        vm.expectRevert("!authorized");
        keeper.setKeeperConfig(_config(1e18));
    }

    function test_SetKeeperConfig_Validates() public {
        IRedemptionOperatorKeeper.KeeperConfig memory config = _config(1e18);
        vm.startPrank(Protocol.DEPLOYER);

        config.minNotional = 0;
        vm.expectRevert("invalid notional range");
        keeper.setKeeperConfig(config);

        config = _config(1e18);
        config.maxNotional = config.minNotional - 1;
        vm.expectRevert("invalid notional range");
        keeper.setKeeperConfig(config);

        config = _config(1e18);
        config.maxNotional = config.minNotional * 256 + 1;
        vm.expectRevert("notional range too wide");
        keeper.setKeeperConfig(config);

        config = _config(0);
        vm.expectRevert("invalid min profit");
        keeper.setKeeperConfig(config);

        config = _config(1e18);
        config.maxGasShareBps = 10_001;
        vm.expectRevert("invalid gas share");
        keeper.setKeeperConfig(config);

        config = _config(1e18);
        config.executionGas = 0;
        vm.expectRevert("invalid execution gas");
        keeper.setKeeperConfig(config);

        // Without a gas cap, execution gas is not needed.
        config.maxGasShareBps = 0;
        keeper.setKeeperConfig(config);
        vm.stopPrank();
    }

    function test_Checker_NotConfigured() public view {
        assertEq(uint8(keeper.status().state), uint8(IRedemptionOperatorKeeper.KeeperState.NotConfigured));
        (bool canExec, bytes memory payload, uint256 maxGasPrice, IRedemptionOperatorKeeper.KeeperState state, bool incomplete) = keeper.checker();
        assertFalse(canExec);
        assertEq(payload.length, 0);
        assertEq(maxGasPrice, 0);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.NotConfigured));
        assertFalse(incomplete);
    }

    // Size search

    function test_Search_TriesEverySizeThenRefinesAroundPeak() public {
        address pair = _syntheticLane(SYNTHETIC_DEPTH);
        _configure(_configNoGasCap(1e18));
        // Every doubling is quoted, including sizes past the peak.
        vm.expectCall(operator.reusdScrvPool(), abi.encodeCall(ICurveExchange.get_dy, (operator.scrvIndex(), operator.reusdIndexScrv(), 320_000e18)), 1);

        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertEq(uint8(current.state), uint8(IRedemptionOperatorKeeper.KeeperState.Ready));
        assertEq(current.pair, pair);
        assertEq(current.routeId, ROUTE_CRVUSD_TO_CRVUSD);
        assertEq(current.loanAsset, operator.crvUsd());
        // Sizes 5k to 320k, then 60k and 120k, which do not beat 80k, then 70k and 100k.
        assertEq(current.quotes, 11);
        assertEq(current.loanAmount, 70_000e18);
        assertEq(current.expectedProfit, 700e18);
    }

    function test_Search_FindsTheHigherOfTwoPeaks() public {
        // Pair A charges 0.95% up to 6,000 reUSD and 1.95% above. Pair B charges 1.5%. Pair A is best
        // at 5,000, profit dips at 10,000 where pair B takes over, then rises to pair B's peak near 50,000.
        SearchHandlerMock handler = new SearchHandlerMock();
        RedemptionVaultMock vault = new RedemptionVaultMock();
        address pairA = address(new RedemptionPairMock(Mainnet.CRVUSD_ERC20, address(vault)));
        address pairB = address(new RedemptionPairMock(Mainnet.CRVUSD_ERC20, address(vault)));
        handler.setFee(pairA, 95, 6000e18, 195);
        handler.setFee(pairB, 150, 0, 0);
        _syntheticFunding(21_000_000e18, address(handler), _pairs(pairA, pairB));
        _configure(_configNoGasCap(1e18));

        (address firstPair, uint256 atFirstSize,,,,) = keeper.isProfitable(5000e18);
        (, uint256 atSecondSize,,,,) = keeper.isProfitable(10_000e18);
        assertEq(firstPair, pairA);
        assertApproxEqAbs(atFirstSize, 50.37e18, 0.01e18);
        assertLt(atSecondSize, atFirstSize, "profit dips after the first size");

        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertEq(current.pair, pairB);
        assertEq(current.loanAmount, 50_000e18);
        assertApproxEqAbs(current.expectedProfit, 117.74e18, 0.01e18);
    }

    function test_Search_ContinuesPastSizesBelowThePairMinimum() public {
        address pair = _syntheticLane(SYNTHETIC_DEPTH);
        IRedemptionOperatorKeeper.KeeperConfig memory config = _configNoGasCap(1e18);
        config.minNotional = 50e18;
        config.maxNotional = 10_000e18;
        _configure(config);

        // The first size buys about 51 reUSD, below the pair's 100 reUSD minimum.
        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertEq(current.pair, pair);
        assertEq(current.loanAmount, 10_000e18);
        assertApproxEqAbs(current.expectedProfit, 185.71e18, 0.01e18);
    }

    function test_Search_TriesEverySizeWhenNoneIsProfitable() public {
        // At 5,000 crvUSD the pool returns 4,850 reUSD. From 160,000 it returns nothing.
        _syntheticLane(1e23);
        _configure(_configNoGasCap(1e18));

        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertEq(uint8(current.state), uint8(IRedemptionOperatorKeeper.KeeperState.NoOpportunity));
        assertEq(current.pairs, 1);
        assertEq(current.quotes, 5);
        assertEq(current.previews, 5);
        assertEq(current.previewsUsable, 5);
        (bool canExec,,, IRedemptionOperatorKeeper.KeeperState state, bool incomplete) = keeper.checker();
        assertFalse(canExec);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.NoOpportunity));
        assertFalse(incomplete);
    }

    function test_Search_StopsAtMaxNotional() public {
        _syntheticLane(SYNTHETIC_DEPTH * 100);
        IRedemptionOperatorKeeper.KeeperConfig memory config = _configNoGasCap(1e18);
        config.maxNotional = 30_000e18;
        _configure(config);

        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        // 5k, 10k, 20k, 30k, then 25k and 27.5k below the best.
        assertEq(current.quotes, 6);
        assertEq(current.loanAmount, 30_000e18);
    }

    function test_Search_SkipsPairsWithoutDebtAndRetriesFailedPairs() public {
        SearchHandlerMock handler = new SearchHandlerMock();
        RedemptionVaultMock vault = new RedemptionVaultMock();
        address empty = address(new EmptyPairMock(Mainnet.CRVUSD_ERC20, address(vault)));
        address failing = address(new RedemptionPairMock(Mainnet.CRVUSD_ERC20, address(vault)));
        address healthy = address(new RedemptionPairMock(Mainnet.CRVUSD_ERC20, address(vault)));
        handler.setFailing(failing);
        _syntheticFunding(SYNTHETIC_DEPTH, address(handler), _pairs(empty, failing, healthy));
        _configure(_configNoGasCap(1e18));
        vm.expectCall(address(handler), abi.encodeWithSelector(IRedemptionHandler.previewRedeem.selector, empty), 0);

        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertEq(current.pair, healthy);
        assertEq(current.pairs, 2);
        assertEq(current.quotes, 11);
        // A failure at one size does not rule the pair out at another.
        assertEq(current.previewsReverted, current.quotes);
        assertEq(current.previewsUsable, current.quotes);

        // A healthy quote stays executable, and the search is flagged as incomplete.
        (bool canExec,,, IRedemptionOperatorKeeper.KeeperState state, bool incomplete) = keeper.checker();
        assertTrue(canExec);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.Ready));
        assertTrue(incomplete);

        uint128[] memory sizes = new uint128[](1);
        sizes[0] = 70_000e18;
        (canExec,,,, incomplete) = keeper.checkerForSizes(sizes);
        assertTrue(canExec);
        assertTrue(incomplete);
    }

    function test_Search_FailedWhenEveryPreviewReverts() public {
        SearchHandlerMock handler = new SearchHandlerMock();
        address pair = address(new RedemptionPairMock(Mainnet.CRVUSD_ERC20, address(new RedemptionVaultMock())));
        handler.setFailing(pair);
        _syntheticFunding(SYNTHETIC_DEPTH, address(handler), _pairs(pair));
        _configure(_configNoGasCap(1e18));

        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertEq(uint8(current.state), uint8(IRedemptionOperatorKeeper.KeeperState.SearchFailed));
        assertGt(current.previews, 0);
        assertEq(current.previewsReverted, current.previews);
        assertEq(current.previewsUsable, 0);

        (bool canExec,,, IRedemptionOperatorKeeper.KeeperState state, bool incomplete) = keeper.checker();
        assertFalse(canExec);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.SearchFailed));
        assertTrue(incomplete);
    }

    function test_Search_RevertsWhenAPreviewRunsOutOfGas() public {
        address pair = address(new RedemptionPairMock(Mainnet.CRVUSD_ERC20, address(new RedemptionVaultMock())));
        _syntheticFunding(SYNTHETIC_DEPTH, address(new GasBurningHandlerMock()), _pairs(pair));
        _configure(_configNoGasCap(1e18));

        // Counting the preview as reverted would hide that the call needed more gas. Forge's default
        // gas allowance is effectively unlimited, so give the call an RPC-sized limit.
        vm.expectRevert("out of gas");
        keeper.checker{ gas: 50_000_000 }();
    }

    function test_Checker_RevertsWithTooLittleGas() public {
        _configure(_config(1e15));
        (bool success,) = address(operator).staticcall{ gas: 5_000_000 }(abi.encodeCall(IRedemptionOperatorKeeper.checker, ()));
        assertFalse(success);
    }

    function test_Search_QuotesEveryRouteIndependently() public {
        // Real frxUSD pairs and funding, with a crvUSD loan route that buys far more frxUSD than usual.
        _onlyFrxUsdPairs();
        _configure(_configNoGasCap(1e15));
        vm.mockCall(operator.crvUsdFrxUsdPool(), _crvUsdToFrxUsdQuote(), abi.encode(6000e18));
        // The USDC route is available and still quoted.
        vm.expectCall(operator.frxUsdCustodian(), abi.encodeWithSelector(IERC4626.previewDeposit.selector));

        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertTrue(current.pair != address(0));
        assertEq(current.routeId, ROUTE_CRVUSD_TO_FRXUSD);
        assertEq(current.loanAmount, 5000e18);
    }

    function test_Search_MatchesLegacyGridOnFork() public {
        _configure(_configNoGasCap(1e15));
        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();

        uint256 gridBest;
        for (uint256 size = 5000; size <= 80_000; size += 5000) {
            (, uint256 profit,,,,) = keeper.isProfitable(size * 1e18);
            if (profit > gridBest) gridBest = profit;
        }
        assertGt(gridBest, 0, "fork block has an opportunity");
        assertGe(current.expectedProfit, gridBest * 98 / 100, "search within 2% of the legacy grid");

        // The chosen quote reproduces exactly through the legacy single-size path.
        uint256 notional = current.routeId == ROUTE_USDC_TO_FRXUSD ? current.loanAmount * 1e12 : current.loanAmount;
        (address pair, uint256 expectedProfit, uint256 redeemAmount, uint8 routeId,,) = keeper.isProfitable(notional);
        assertEq(routeId, current.routeId);
        assertEq(pair, current.pair);
        assertEq(expectedProfit, current.expectedProfit);
        assertEq(redeemAmount, current.redeemAmount);
    }

    // Per-call size selection

    function test_CustomSearch_RequiresConfiguredPolicy() public view {
        uint128[] memory sizes = new uint128[](1);
        sizes[0] = 10_000e18;
        (bool canExec,,, IRedemptionOperatorKeeper.KeeperState state,) = keeper.checkerForRange(5000e18, 10_000e18);
        assertFalse(canExec);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.NotConfigured));
        (canExec,,, state,) = keeper.checkerForSizes(sizes);
        assertFalse(canExec);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.NotConfigured));
    }

    function test_CustomSearch_ValidatesInput() public {
        vm.expectRevert("invalid notional range");
        keeper.checkerForRange(2e18, 1e18);
        vm.expectRevert("notional range too wide");
        keeper.checkerForRange(1e18, 257e18);
        vm.expectRevert("invalid size count");
        keeper.checkerForSizes(new uint128[](0));
        vm.expectRevert("invalid size count");
        keeper.checkerForSizes(new uint128[](17));
        vm.expectRevert("invalid size");
        keeper.checkerForSizes(new uint128[](1));
    }

    function test_CustomSearch_ExactSizesAndRangeLeaveDefaultsIntact() public {
        address pair = _syntheticLane(SYNTHETIC_DEPTH);
        IRedemptionOperatorKeeper.KeeperConfig memory config = _configNoGasCap(1e18);
        config.maxNotional = 20_000e18;
        _configure(config);

        // An explicit list searches only its own sizes. The range can refine toward the 70k optimum.
        uint128[] memory sizes = new uint128[](2);
        sizes[0] = 80_000e18;
        sizes[1] = 20_000e18;
        (bool canExec, bytes memory payload, uint256 cap,, bool incomplete) = keeper.checkerForSizes(sizes);
        assertTrue(canExec);
        assertFalse(incomplete);
        assertEq(payload, abi.encodeCall(IRedemptionOperatorKeeper.execute, (pair, 1, 80_000e18, 1e18, cap, 0)));
        (canExec, payload,,,) = keeper.checkerForRange(20_000e18, 160_000e18);
        assertTrue(canExec);
        assertEq(payload, abi.encodeCall(IRedemptionOperatorKeeper.execute, (pair, 1, 70_000e18, 1e18, cap, 0)));
        assertEq(keeper.status().loanAmount, 20_000e18);
        assertEq(abi.encode(keeper.keeperConfig()), abi.encode(config));
    }

    function test_CustomSearch_SharesProfitAndGasChecks() public {
        _syntheticLane(SYNTHETIC_DEPTH);
        _configure(_config(690e18));
        _mockEthUsd(2000e8, block.timestamp);
        uint128[] memory sizes = new uint128[](1);
        sizes[0] = 10_000e18;
        (bool canExec,,, IRedemptionOperatorKeeper.KeeperState state,) = keeper.checkerForSizes(sizes);
        assertFalse(canExec);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.BelowMinProfit));
        vm.txGasPrice(0);
        (canExec,,, state,) = keeper.checkerForRange(70_000e18, 70_000e18);
        assertFalse(canExec);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.GasPriceNotSet));
    }

    function test_CustomSearch_ExecutesSameQuoteOnFork() public {
        _configure(_config(1e15));
        IRedemptionOperatorKeeper.KeeperStatus memory quote = keeper.status();
        uint128[] memory sizes = new uint128[](1);
        sizes[0] = uint128(quote.routeId == ROUTE_USDC_TO_FRXUSD ? quote.loanAmount * 1e12 : quote.loanAmount);
        (bool canExec, bytes memory payload, uint256 cap,,) = keeper.checkerForSizes(sizes);
        assertTrue(canExec);
        assertEq(cap, quote.maxGasPrice);
        (, bytes memory defaultPayload,,,) = keeper.checker();
        assertEq(payload, defaultPayload);
        (, bytes memory rangePayload,,,) = keeper.checkerForRange(sizes[0], sizes[0]);
        assertEq(payload, rangePayload);

        vm.prank(bot);
        (bool success, bytes memory result) = address(operator).call(payload);
        assertTrue(success);
        assertGe(abi.decode(result, (uint256)), quote.minProfit);
        assertEq(keeper.executionCount(), 1);
    }

    function test_CustomSearch_LegacyGridFitsReadBudget() public {
        _configure(_config(1e15));
        uint128[] memory sizes = new uint128[](16);
        for (uint128 i = 0; i < sizes.length; i++) {
            sizes[i] = (i + 1) * 5000e18;
        }
        uint256 beforeGas = gasleft();
        (bool canExec,,,,) = keeper.checkerForSizes{ gas: 50_000_000 }(sizes);
        uint256 used = beforeGas - gasleft();
        assertTrue(canExec);
        emit log_named_uint("16-size checker gas", used);
        assertLt(used, 50_000_000);
    }

    // Policy

    function test_Status_BelowMinProfit() public {
        _syntheticLane(SYNTHETIC_DEPTH);
        _configure(_configNoGasCap(1_000_000e18));
        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertEq(uint8(current.state), uint8(IRedemptionOperatorKeeper.KeeperState.BelowMinProfit));
        assertGt(current.expectedProfit, 0);
        (bool canExec,,, IRedemptionOperatorKeeper.KeeperState state,) = keeper.checker();
        assertFalse(canExec);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.BelowMinProfit));
    }

    function test_Status_GasCapFromExpectedProfit() public {
        _syntheticLane(SYNTHETIC_DEPTH);
        _configure(_config(1e18));
        _mockEthUsd(2000e8, block.timestamp);

        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        // Half the expected profit, in ETH at $2,000, spread over 1.5M gas.
        uint256 gasBudget = current.expectedProfit / 2;
        assertEq(current.minProfit, gasBudget, "realized profit must cover the gas budget");
        assertEq(current.maxGasPrice, gasBudget * 1e8 / 2000e8 / 1_500_000);
        assertEq(uint8(current.state), uint8(IRedemptionOperatorKeeper.KeeperState.Ready));

        // The read's gas price is what `execute` checks.
        vm.txGasPrice(current.maxGasPrice);
        assertEq(uint8(keeper.status().state), uint8(IRedemptionOperatorKeeper.KeeperState.Ready));
        vm.txGasPrice(current.maxGasPrice + 1);
        (bool canExec, bytes memory payload, uint256 maxGasPrice, IRedemptionOperatorKeeper.KeeperState state,) = keeper.checker();
        assertFalse(canExec);
        assertEq(payload.length, 0);
        assertEq(maxGasPrice, current.maxGasPrice);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.GasPriceTooHigh));
    }

    function test_Status_GasPriceNotSet() public {
        _syntheticLane(SYNTHETIC_DEPTH);
        _configure(_config(1e18));
        _mockEthUsd(2000e8, block.timestamp);

        // `eth_call` without fee fields runs at a zero gas price.
        vm.txGasPrice(0);
        (bool canExec, bytes memory payload, uint256 maxGasPrice, IRedemptionOperatorKeeper.KeeperState state,) = keeper.checker();
        assertFalse(canExec);
        assertEq(payload.length, 0);
        assertGt(maxGasPrice, 0);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.GasPriceNotSet));

        // Without a gas cap, the read's gas price does not matter.
        _configure(_configNoGasCap(1e18));
        (canExec,,, state,) = keeper.checker();
        assertTrue(canExec);
        assertEq(uint8(state), uint8(IRedemptionOperatorKeeper.KeeperState.Ready));
    }

    function test_Status_MinProfitFloorWhenGasBudgetIsSmall() public {
        _syntheticLane(SYNTHETIC_DEPTH);
        IRedemptionOperatorKeeper.KeeperConfig memory config = _config(600e18);
        config.maxGasShareBps = 100;
        _configure(config);
        _mockEthUsd(2000e8, block.timestamp);
        assertEq(keeper.status().minProfit, 600e18);
    }

    function test_Status_EthPriceUnavailable() public {
        _syntheticLane(SYNTHETIC_DEPTH);
        _configure(_config(1e18));

        _mockEthUsd(2000e8, block.timestamp - 1 days - 1);
        assertEq(uint8(keeper.status().state), uint8(IRedemptionOperatorKeeper.KeeperState.EthPriceUnavailable));

        _mockEthUsd(0, block.timestamp);
        assertEq(uint8(keeper.status().state), uint8(IRedemptionOperatorKeeper.KeeperState.EthPriceUnavailable));

        vm.mockCallRevert(operator.ethUsdFeed(), abi.encodeCall(IChainlinkOracle.latestRoundData, ()), "");
        assertEq(uint8(keeper.status().state), uint8(IRedemptionOperatorKeeper.KeeperState.EthPriceUnavailable));

        // Disabling the cap removes the dependency on the feed.
        _configure(_configNoGasCap(1e18));
        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertEq(uint8(current.state), uint8(IRedemptionOperatorKeeper.KeeperState.Ready));
        assertEq(current.maxGasPrice, type(uint256).max);
        assertEq(current.minProfit, 1e18);
    }

    // Execution

    function test_Checker_PayloadExecutesOnFork() public {
        _configure(_config(1e15));
        uint256 gasPrice = keeper.status().maxGasPrice / 2;
        vm.txGasPrice(gasPrice);

        (bool canExec, bytes memory payload, uint256 maxGasPrice,,) = keeper.checker();
        assertTrue(canExec, "fork block has an opportunity");
        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertEq(payload, abi.encodeCall(IRedemptionOperatorKeeper.execute, (current.pair, current.routeId, current.loanAmount, current.minProfit, maxGasPrice, 0)));

        uint256 treasuryBefore = IERC20(operator.crvUsd()).balanceOf(operator.treasury());
        vm.expectEmit(true, true, true, false, address(operator));
        emit RedemptionExecuted(bot, current.pair, current.routeId, current.loanAsset, current.loanAmount, current.redeemAmount, 0);
        vm.prank(bot);
        (bool success, bytes memory result) = address(operator).call(payload);
        assertTrue(success, "payload executes");

        uint256 profit = abi.decode(result, (uint256));
        assertEq(IERC20(operator.crvUsd()).balanceOf(operator.treasury()) - treasuryBefore, profit, "returned profit matches transfer");
        assertGe(profit, current.minProfit);
        assertApproxEqRel(profit, current.expectedProfit, 0.01e18);
        assertEq(keeper.executionCount(), 1);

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
        (bool canExec, bytes memory payload, uint256 maxGasPrice,,) = keeper.checker();
        assertTrue(canExec);

        vm.txGasPrice(maxGasPrice + 1);
        vm.prank(bot);
        (bool success, bytes memory result) = address(operator).call(payload);
        assertFalse(success);
        assertEq(result, abi.encodeWithSignature("Error(string)", "gas price too high"));
    }

    function test_Execute_Restricted() public {
        vm.expectRevert("caller !approved");
        keeper.execute(address(1), ROUTE_CRVUSD_TO_CRVUSD, 1, 1, type(uint256).max, 0);
    }

    function test_Execute_LegacyExecutionAdvancesSequence() public {
        _configure(_config(1e15));
        IRedemptionOperatorKeeper.KeeperStatus memory current = keeper.status();
        assertEq(current.sequence, 0);
        assertTrue(current.pair != address(0));

        vm.prank(bot);
        keeper.executeRedemption(current.pair, current.routeId, current.loanAmount, 0, 1, type(uint256).max);
        assertEq(keeper.executionCount(), 1);
        assertEq(keeper.status().sequence, 1);

        vm.prank(bot);
        vm.expectRevert("stale quote");
        keeper.execute(current.pair, current.routeId, current.loanAmount, 1, type(uint256).max, 0);
    }

    // Budgets

    function test_Checker_GasOnFork() public {
        _configure(_config(1e15));
        uint256 used = _checkerGas();
        emit log_named_uint("checker gas", used);
        assertLt(used, 30_000_000);
    }

    function test_Checker_GasWithTwiceThePairs() public {
        address[] memory pairs = registry.getAllPairAddresses();
        address[] memory doubled = new address[](pairs.length * 2);
        for (uint256 i = 0; i < pairs.length; i++) {
            doubled[i] = pairs[i];
            doubled[i + pairs.length] = pairs[i];
        }
        vm.mockCall(address(registry), abi.encodeWithSelector(IResupplyRegistry.getAllPairAddresses.selector), abi.encode(doubled));
        _configure(_config(1e15));

        uint256 used = _checkerGas();
        emit log_named_uint("checker gas, twice the pairs", used);
        // Reth and Geth cap `eth_call` at 50M gas by default.
        assertLt(used, 50_000_000);
    }

    // Helpers

    function _checkerGas() internal view returns (uint256) {
        uint256 gasBefore = gasleft();
        keeper.checker{ gas: 50_000_000 }();
        return gasBefore - gasleft();
    }

    function _config(uint256 minProfit) internal pure returns (IRedemptionOperatorKeeper.KeeperConfig memory) {
        return IRedemptionOperatorKeeper.KeeperConfig({ minNotional: 5000e18, maxNotional: 320_000e18, minProfit: uint128(minProfit), executionGas: 1_500_000, maxGasShareBps: 5000 });
    }

    function _configNoGasCap(uint256 minProfit) internal pure returns (IRedemptionOperatorKeeper.KeeperConfig memory config) {
        config = _config(minProfit);
        config.maxGasShareBps = 0;
    }

    function _configure(IRedemptionOperatorKeeper.KeeperConfig memory config) internal {
        vm.prank(Protocol.DEPLOYER);
        keeper.setKeeperConfig(config);
    }

    function _mockEthUsd(int256 answer, uint256 updatedAt) internal {
        vm.mockCall(operator.ethUsdFeed(), abi.encodeCall(IChainlinkOracle.latestRoundData, ()), abi.encode(uint80(1), answer, updatedAt, updatedAt, uint80(1)));
    }

    function _pairs(address a) internal pure returns (address[] memory pairs) {
        pairs = new address[](1);
        pairs[0] = a;
    }

    function _pairs(address a, address b) internal pure returns (address[] memory pairs) {
        pairs = new address[](2);
        pairs[0] = a;
        pairs[1] = b;
    }

    function _pairs(address a, address b, address c) internal pure returns (address[] memory pairs) {
        pairs = new address[](3);
        pairs[0] = a;
        pairs[1] = b;
        pairs[2] = c;
    }

    /// @dev One crvUSD pair with a synthetic route 1 profit curve, and frxUSD routes disabled.
    function _syntheticLane(uint256 depth) internal returns (address pair) {
        pair = address(new RedemptionPairMock(Mainnet.CRVUSD_ERC20, address(new RedemptionVaultMock())));
        _syntheticFunding(depth, address(new SearchHandlerMock()), _pairs(pair));
    }

    function _syntheticFunding(uint256 depth, address handler, address[] memory pairs) internal {
        vm.etch(operator.sCrvUsd(), address(new IdentityVaultMock()).code);
        vm.etch(operator.reusdScrvPool(), address(new ConcaveReusdPoolMock(depth)).code);
        vm.mockCall(operator.crvUsdFlashLender(), abi.encodeWithSelector(IERC3156FlashLender.flashFee.selector), abi.encode(0));
        vm.mockCall(operator.crvUsdFlashLender(), abi.encodeWithSelector(IERC3156FlashLender.maxFlashLoan.selector), abi.encode(type(uint256).max));
        vm.mockCall(operator.frxUsd(), abi.encodeCall(IFrxUsd.isPaused, ()), abi.encode(true));
        vm.mockCall(address(registry), abi.encodeWithSelector(IResupplyRegistry.redemptionHandler.selector), abi.encode(handler));
        vm.mockCall(address(registry), abi.encodeWithSelector(IResupplyRegistry.getAllPairAddresses.selector), abi.encode(pairs));
    }

    function _crvUsdToFrxUsdQuote() internal view returns (bytes memory) {
        return abi.encodeWithSelector(ICurveExchange.get_dy.selector, operator.crvUsdIndexFrxPool(), operator.frxUsdIndexFrxPool());
    }

    function _onlyFrxUsdPairs() internal {
        address[] memory all = registry.getAllPairAddresses();
        uint256 count;
        for (uint256 i = 0; i < all.length; i++) {
            if (IResupplyPair(all[i]).underlying() == Mainnet.FRXUSD_ERC20) all[count++] = all[i];
        }
        assembly {
            mstore(all, count)
        }
        vm.mockCall(address(registry), abi.encodeWithSelector(IResupplyRegistry.getAllPairAddresses.selector), abi.encode(all));
    }
}
