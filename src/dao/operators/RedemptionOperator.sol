// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import { ReentrancyGuardUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC3156FlashBorrower } from "@openzeppelin/contracts/interfaces/IERC3156FlashBorrower.sol";
import { IERC3156FlashLender } from "@openzeppelin/contracts/interfaces/IERC3156FlashLender.sol";
import { TransientSlot } from "@openzeppelin/contracts/utils/TransientSlot.sol";
import { IChainlinkOracle } from "src/interfaces/chainlink/IChainlinkOracle.sol";
import { IConvexStaking } from "src/interfaces/convex/IConvexStaking.sol";
import { ICurveExchange } from "src/interfaces/curve/ICurveExchange.sol";
import { IERC4626 } from "src/interfaces/IERC4626.sol";
import { IFrxUsd } from "src/interfaces/frax/IFrxUsd.sol";
import { IMorpho, IMorphoFlashLoanCallback } from "src/interfaces/IMorpho.sol";
import { IRedemptionHandler } from "src/interfaces/IRedemptionHandler.sol";
import { IRedemptionOperatorKeeper } from "src/interfaces/IRedemptionOperatorKeeper.sol";
import { IResupplyPair } from "src/interfaces/IResupplyPair.sol";
import { IResupplyRegistry } from "src/interfaces/IResupplyRegistry.sol";
import { BaseUpgradeableOperator } from "src/dao/operators/BaseUpgradeableOperator.sol";

contract RedemptionOperator is BaseUpgradeableOperator, ReentrancyGuardUpgradeable, IERC3156FlashBorrower, IMorphoFlashLoanCallback, IRedemptionOperatorKeeper {
    using SafeERC20 for IERC20;
    using TransientSlot for *;

    uint8 internal constant ROUTE_NONE = 0;
    uint8 internal constant ROUTE_CRVUSD_TO_CRVUSD = 1;
    uint8 internal constant ROUTE_CRVUSD_TO_FRXUSD = 2;
    uint8 internal constant ROUTE_USDC_TO_FRXUSD = 3;

    uint256 internal constant USDC_WAD_SCALE = 1e12;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant MAX_DOUBLINGS = 8;
    uint256 internal constant MAX_CUSTOM_SIZES = 16;
    uint256 internal constant REFINE_ROUNDS = 2;
    uint256 internal constant ETH_USD_SCALE = 1e8;
    uint256 internal constant ETH_USD_MAX_AGE = 1 days;
    bytes32 private constant LAST_PROFIT_SLOT = keccak256("resupply.RedemptionOperator.lastProfit");

    struct CallbackData {
        address caller;
        address pair;
        uint8 routeId;
        uint256 loanAmount;
        uint256 minReusdFromSwap;
        uint256 minProfit;
        uint256 maxFeePct;
    }

    struct FundingQuote {
        bool available;
        uint8 routeId;
        uint256 loanAmount;
        uint256 redeemAmount;
        uint256 settlementAmount;
    }

    struct BestQuote {
        address pair;
        uint256 expectedProfit;
        uint256 redeemAmount;
        uint8 routeId;
        address loanAsset;
        uint256 loanAmount;
    }

    struct Candidate {
        address pair;
        address underlying;
        uint256 minimumRedemption;
        uint256 maxShares;
        bool maxSharesLoaded;
    }

    struct Search {
        address handler;
        Candidate[] candidates;
        uint256 crvUsdPairs;
        uint256 frxUsdPairs;
        uint256 quotes;
        uint256 previews;
        uint256 previewsReverted;
        uint256 previewsUsable;
    }

    bytes32 private constant FLASH_CALLBACK_SUCCESS = keccak256("ERC3156FlashBorrower.onFlashLoan");

    address public constant registry = 0x10101010E0C3171D894B71B3400668aF311e7D94;
    address public constant reusd = 0x57aB1E0003F623289CD798B1824Be09a793e4Bec;
    address public constant treasury = 0x4444444455bF42de586A88426E5412971eA48324;
    address public constant crvUsd = 0xf939E0A03FB07F59A73314E73794Be0E57ac1b4E;
    address public constant frxUsd = 0xCAcd6fd266aF91b8AeD52aCCc382b4e165586E29;
    address public constant usdc = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address public constant sCrvUsd = 0x0655977FEb2f289A4aB78af67BAB0d17aAb84367;
    address public constant sFrxUsd = 0xcf62F905562626CfcDD2261162a51fd02Fc9c5b6;
    address public constant crvUsdFlashLender = 0x26dE7861e213A5351F6ED767d00e0839930e9eE1;
    address public constant convexBooster = 0xF403C135812408BFbE8713b5A23a04b3D48AAE31;
    address public constant morpho = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address public constant frxUsdCustodian = 0x4F95C5bA0C7c69FB2f9340E190cCeE890B3bd87c;
    address public constant reusdScrvPool = 0xc522A6606BBA746d7960404F22a3DB936B6F4F50;
    address public constant reusdSfrxPool = 0xed785Af60bEd688baa8990cD5c4166221599A441;
    address public constant frxusdSfrxusdPool = 0xF292eB6c5dcb693Eaaf392D0562a01C3710E5978;
    address public constant crvUsdFrxUsdPool = 0x13e12BB0E6A2f1A3d6901a59a9d585e89A6243e1;
    address public constant ethUsdFeed = 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419;

    // Token indices
    int128 public constant scrvIndex = 1;
    int128 public constant reusdIndexScrv = 0;
    int128 public constant sfrxIndex = 1;
    int128 public constant reusdIndexSfrx = 0;
    int128 public constant frxusdIndexFraxPool = 1;
    int128 public constant sfrxusdIndexFraxPool = 0;
    int128 public constant crvUsdIndexFrxPool = 1;
    int128 public constant frxUsdIndexFrxPool = 0;

    mapping(address => bool) public override approvedCallers;
    address public manager;
    bytes32 private activeCallbackHash;
    KeeperConfig private _keeperConfig;
    /// @notice Number of completed executions. A quote is valid only while this is unchanged.
    uint256 public executionCount;

    event CallerApproved(address indexed account, bool status);
    event ManagerSet(address indexed manager);
    event KeeperConfigSet(uint256 minNotional, uint256 maxNotional, uint256 minProfit, uint256 executionGas, uint256 maxGasShareBps);
    event RedemptionExecuted(address indexed caller, address indexed pair, uint8 indexed routeId, address loanAsset, uint256 loanAmount, uint256 reusdAmount, uint256 profit);
    event Swept(address indexed token, address indexed to, uint256 amount);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    modifier onlyApproved() {
        require(approvedCallers[msg.sender], "caller !approved");
        _;
    }

    modifier onlyOwnerOrManager() {
        require(msg.sender == manager || msg.sender == owner(), "!authorized");
        _;
    }

    function initialize(address _manager, address[] calldata _callers) external initializer {
        require(_manager != address(0), "invalid manager");
        __ReentrancyGuard_init();
        _setApprovals(type(uint256).max);

        manager = _manager;
        emit ManagerSet(_manager);

        uint256 length = _callers.length;
        for (uint256 i = 0; i < length; i++) {
            address caller = _callers[i];
            require(caller != address(0), "invalid account");
            approvedCallers[caller] = true;
            emit CallerApproved(caller, true);
        }
    }

    function setApprovals() external onlyOwnerOrManager {
        _setApprovals(type(uint256).max);
    }

    function revokeAllApprovals() external onlyOwnerOrManager {
        _setApprovals(0);
    }

    function setManager(address _manager) external onlyOwner {
        require(_manager != address(0), "invalid manager");
        manager = _manager;
        emit ManagerSet(_manager);
    }

    function setApprovedCaller(address _caller, bool _status) external onlyOwnerOrManager {
        require(_caller != address(0), "invalid account");
        approvedCallers[_caller] = _status;
        emit CallerApproved(_caller, _status);
    }

    /// @notice Set the default search range and the profit and gas policy shared by all checker calls.
    function setKeeperConfig(KeeperConfig calldata config) external onlyOwnerOrManager {
        _validateRange(config.minNotional, config.maxNotional);
        require(config.minProfit != 0, "invalid min profit");
        require(config.maxGasShareBps <= BPS, "invalid gas share");
        require(config.maxGasShareBps == 0 || config.executionGas != 0, "invalid execution gas");

        _keeperConfig = config;
        emit KeeperConfigSet(config.minNotional, config.maxNotional, config.minProfit, config.executionGas, config.maxGasShareBps);
    }

    function _validateRange(uint128 minNotional, uint128 maxNotional) internal pure {
        require(minNotional != 0 && maxNotional >= minNotional, "invalid notional range");
        require(maxNotional <= uint256(minNotional) << MAX_DOUBLINGS, "notional range too wide");
    }

    function keeperConfig() external view override returns (KeeperConfig memory) {
        return _keeperConfig;
    }

    /// @notice Executes a quote from `checker`. Keepers should send `execPayload` unchanged.
    /// @param pair Pair to redeem from.
    /// @param routeId Append-only route identifier.
    /// @param loanAmount Loan amount in the loan asset's native units.
    /// @param minProfit Least crvUSD profit the transaction may realize. It also bounds swap slippage and the redemption fee.
    /// @param maxGasPrice Highest effective gas price the quote allows.
    /// @param sequence `executionCount` when the quote was made.
    /// @return profit crvUSD sent to the treasury.
    function execute(address pair, uint8 routeId, uint256 loanAmount, uint256 minProfit, uint256 maxGasPrice, uint256 sequence) external override onlyApproved nonReentrant returns (uint256 profit) {
        // Fail cheaply when another execution has already used this quote.
        require(sequence == executionCount, "stale quote");
        require(tx.gasprice <= maxGasPrice, "gas price too high");
        return _execute(pair, routeId, loanAmount, 0, minProfit, type(uint256).max);
    }

    /// @notice Executes exactly one previously quoted redemption route.
    /// @param bestPair Pair returned by `isProfitable`.
    /// @param routeId Append-only route identifier returned by `isProfitable`.
    /// @param loanAmount Native-unit loan amount returned by `isProfitable`.
    /// @param minReusdFromSwap Minimum reUSD acquired before redemption.
    /// @param minProfit Minimum realized profit, denominated in crvUSD.
    /// @param maxFeePct Max redemption fee percentage (1e18 precision).
    function executeRedemption(address bestPair, uint8 routeId, uint256 loanAmount, uint256 minReusdFromSwap, uint256 minProfit, uint256 maxFeePct) external override onlyApproved nonReentrant {
        _execute(bestPair, routeId, loanAmount, minReusdFromSwap, minProfit, maxFeePct);
    }

    function _execute(address bestPair, uint8 routeId, uint256 loanAmount, uint256 minReusdFromSwap, uint256 minProfit, uint256 maxFeePct) internal returns (uint256 profit) {
        require(loanAmount != 0, "invalid loan amount");
        require(minProfit != 0, "invalid min profit");
        require(activeCallbackHash == bytes32(0), "execution active");

        (address loanAsset, address lender, address pairUnderlying) = _routeConfiguration(routeId);
        require(IResupplyPair(bestPair).underlying() == pairUnderlying, "incompatible pair");

        bytes memory data = abi.encode(CallbackData({ caller: msg.sender, pair: bestPair, routeId: routeId, loanAmount: loanAmount, minReusdFromSwap: minReusdFromSwap, minProfit: minProfit, maxFeePct: maxFeePct }));
        activeCallbackHash = keccak256(data);

        if (lender == crvUsdFlashLender) {
            bool success = IERC3156FlashLender(lender).flashLoan(IERC3156FlashBorrower(address(this)), loanAsset, loanAmount, data);
            require(success, "flash loan failed");
        } else {
            IMorpho(lender).flashLoan(loanAsset, loanAmount, data);
        }
        require(activeCallbackHash == bytes32(0), "callback not executed");
        return LAST_PROFIT_SLOT.asUint256().tload();
    }

    /// @notice Finds the best redemption across pairs, routes and sizes, and returns a ready-to-send transaction.
    /// @dev Call with a gas price; see `IRedemptionOperatorKeeper`.
    /// @return canExec True when `execPayload` is ready to send.
    /// @return execPayload Call to send to this contract unchanged.
    /// @return maxGasPrice Highest effective gas price the payload accepts.
    /// @return state Why the payload is or is not ready.
    /// @return incomplete True when at least one preview reverted, so a pair was not quoted at some size.
    function checker() external view override returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice, KeeperState state, bool incomplete) {
        return _checker(_status(_keeperConfig, new uint128[](0)));
    }

    /// @inheritdoc IRedemptionOperatorKeeper
    function checkerForRange(uint128 minNotional, uint128 maxNotional) external view override returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice, KeeperState state, bool incomplete) {
        _validateRange(minNotional, maxNotional);
        KeeperConfig memory config = _keeperConfig;
        config.minNotional = minNotional;
        config.maxNotional = maxNotional;
        return _checker(_status(config, new uint128[](0)));
    }

    /// @inheritdoc IRedemptionOperatorKeeper
    function checkerForSizes(uint128[] calldata sizes) external view override returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice, KeeperState state, bool incomplete) {
        require(sizes.length != 0 && sizes.length <= MAX_CUSTOM_SIZES, "invalid size count");
        for (uint256 i = 0; i < sizes.length; i++) {
            require(sizes[i] != 0, "invalid size");
        }
        return _checker(_status(_keeperConfig, sizes));
    }

    function _checker(KeeperStatus memory current) internal view returns (bool canExec, bytes memory execPayload, uint256 maxGasPrice, KeeperState state, bool incomplete) {
        maxGasPrice = current.maxGasPrice;
        state = current.state;
        incomplete = current.previewsReverted != 0;
        if (state == KeeperState.Ready) {
            canExec = true;
            execPayload = abi.encodeCall(this.execute, (current.pair, current.routeId, current.loanAmount, current.minProfit, maxGasPrice, current.sequence));
        }
    }

    /// @notice Runs the `checker` search and reports the best quote, why it is or is not ready, and search coverage.
    function status() external view override returns (KeeperStatus memory) {
        return _status(_keeperConfig, new uint128[](0));
    }

    function _status(KeeperConfig memory config, uint128[] memory sizes) internal view returns (KeeperStatus memory current) {
        current.sequence = executionCount;
        // Only the stored policy supplies minProfit, even when a caller selects a custom range.
        if (config.minProfit == 0) {
            current.state = KeeperState.NotConfigured;
            return current;
        }

        Search memory search = _loadSearch();
        BestQuote memory best;
        // Ties go to the lower route ID.
        for (uint8 routeId = ROUTE_CRVUSD_TO_CRVUSD; routeId <= ROUTE_USDC_TO_FRXUSD; routeId++) {
            best = _better(best, _searchRoute(search, routeId, config, sizes));
        }

        current.pair = best.pair;
        current.routeId = best.routeId;
        current.loanAsset = best.loanAsset;
        current.loanAmount = best.loanAmount;
        current.redeemAmount = best.redeemAmount;
        current.expectedProfit = best.expectedProfit;
        current.pairs = search.crvUsdPairs + search.frxUsdPairs;
        current.quotes = search.quotes;
        current.previews = search.previews;
        current.previewsReverted = search.previewsReverted;
        current.previewsUsable = search.previewsUsable;

        if (best.pair == address(0)) {
            // No preview was usable and at least one reverted, so the search could not see the market.
            current.state = search.previewsReverted != 0 && search.previewsUsable == 0 ? KeeperState.SearchFailed : KeeperState.NoOpportunity;
            return current;
        }
        if (best.expectedProfit < config.minProfit) {
            current.state = KeeperState.BelowMinProfit;
            return current;
        }

        // Gas may cost up to `maxGasShareBps` of expected profit, and the realized profit must be at
        // least that budget. Execution then covers its gas at the configured gas units and ETH price,
        // with crvUSD at one dollar.
        uint256 gasBudget = best.expectedProfit * config.maxGasShareBps / BPS;
        current.minProfit = gasBudget > config.minProfit ? gasBudget : config.minProfit;
        if (config.maxGasShareBps == 0) {
            current.maxGasPrice = type(uint256).max;
            return current;
        }

        (bool priced, uint256 ethUsd) = _ethUsdPrice();
        if (!priced) {
            current.state = KeeperState.EthPriceUnavailable;
            return current;
        }
        current.maxGasPrice = gasBudget * ETH_USD_SCALE / ethUsd / config.executionGas;
        // `eth_call` without a gas price runs at a zero gas price and a zero base fee.
        if (tx.gasprice == 0) current.state = KeeperState.GasPriceNotSet;
        else if (tx.gasprice > current.maxGasPrice) current.state = KeeperState.GasPriceTooHigh;
    }

    function _ethUsdPrice() internal view returns (bool priced, uint256 price) {
        try IChainlinkOracle(ethUsdFeed).latestRoundData() returns (uint80, int256 answer, uint256, uint256 updatedAt, uint80) {
            if (answer <= 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > ETH_USD_MAX_AGE) return (false, 0);
            return (true, uint256(answer));
        } catch {
            return (false, 0);
        }
    }

    function _loadSearch() internal view returns (Search memory search) {
        search.handler = _redemptionHandler();
        address[] memory pairs = IResupplyRegistry(registry).getAllPairAddresses();
        search.candidates = new Candidate[](pairs.length);

        for (uint256 i = 0; i < pairs.length; i++) {
            IResupplyPair pair = IResupplyPair(pairs[i]);
            address underlying = pair.underlying();
            if (underlying != crvUsd && underlying != frxUsd) continue;

            // A pair without debt cannot be redeemed at any size.
            (uint128 borrowed,) = pair.totalBorrow();
            if (borrowed == 0) continue;

            Candidate memory candidate = search.candidates[i];
            candidate.pair = pairs[i];
            candidate.underlying = underlying;
            candidate.minimumRedemption = pair.minimumRedemption();
            if (underlying == crvUsd) search.crvUsdPairs++;
            else search.frxUsdPairs++;
        }
    }

    /// @dev An explicit list is exhaustive. Otherwise, the default search quotes every doubling from
    /// `minNotional` to `maxNotional`, then narrows twice around the best of them. Profit can peak
    /// more than once, because a pair's fee steps up with redemption size and the best pair changes
    /// with size, so the coarse pass never stops early.
    function _searchRoute(Search memory search, uint8 routeId, KeeperConfig memory config, uint128[] memory sizes) internal view returns (BestQuote memory best) {
        (,, address underlying) = _routeConfiguration(routeId);
        if ((underlying == crvUsd ? search.crvUsdPairs : search.frxUsdPairs) == 0) return best;

        if (sizes.length != 0) {
            for (uint256 i = 0; i < sizes.length; i++) {
                best = _better(best, _quoteRoute(search, routeId, sizes[i]));
            }
            return best;
        }

        uint256 bestSize;
        uint256 lowerSize;
        uint256 upperSize;
        uint256 previousSize;
        uint256 size = config.minNotional;
        while (true) {
            BestQuote memory quote = _quoteRoute(search, routeId, size);
            if (quote.expectedProfit > best.expectedProfit) {
                (best, bestSize, lowerSize, upperSize) = (quote, size, previousSize, 0);
            } else if (bestSize != 0 && bestSize == previousSize) {
                upperSize = size;
            }
            if (size == config.maxNotional) break;
            previousSize = size;
            size = size * 2 < config.maxNotional ? size * 2 : config.maxNotional;
        }
        if (best.pair == address(0)) return best;

        for (uint256 i = 0; i < REFINE_ROUNDS; i++) {
            uint256 below = lowerSize == 0 ? 0 : (lowerSize + bestSize) / 2;
            uint256 above = upperSize == 0 ? 0 : (bestSize + upperSize) / 2;
            BestQuote memory belowQuote;
            BestQuote memory aboveQuote;
            if (below != 0) belowQuote = _quoteRoute(search, routeId, below);
            if (above != 0) aboveQuote = _quoteRoute(search, routeId, above);

            if (belowQuote.expectedProfit > best.expectedProfit && belowQuote.expectedProfit >= aboveQuote.expectedProfit) {
                (upperSize, bestSize, best) = (bestSize, below, belowQuote);
            } else if (aboveQuote.expectedProfit > best.expectedProfit) {
                (lowerSize, bestSize, best) = (bestSize, above, aboveQuote);
            } else {
                if (below != 0) lowerSize = below;
                if (above != 0) upperSize = above;
            }
        }
    }

    function _better(BestQuote memory current, BestQuote memory candidate) internal pure returns (BestQuote memory) {
        return candidate.expectedProfit > current.expectedProfit ? candidate : current;
    }

    /// @dev Quotes the best pair for one route at one stablecoin notional. `isProfitable` and `checker` share it.
    function _quoteRoute(Search memory search, uint8 routeId, uint256 notionalWad) internal view returns (BestQuote memory quote) {
        FundingQuote memory funding = _quoteFunding(routeId, notionalWad);
        if (!funding.available) return quote;
        search.quotes++;

        (,, address underlying) = _routeConfiguration(routeId);
        address bestPair;
        uint256 bestUnderlying;
        for (uint256 i = 0; i < search.candidates.length; i++) {
            Candidate memory candidate = search.candidates[i];
            if (candidate.underlying != underlying) continue;

            // Every pair shares the funding, so the largest output is the most profitable.
            uint256 underlyingAmount = _previewCandidate(search, candidate, funding.redeemAmount);
            if (underlyingAmount > bestUnderlying) {
                bestUnderlying = underlyingAmount;
                bestPair = candidate.pair;
            }
        }
        if (bestPair == address(0)) return quote;

        uint256 profit = _quoteProfit(funding, bestUnderlying);
        if (profit == 0) return quote;
        return BestQuote({ pair: bestPair, expectedProfit: profit, redeemAmount: funding.redeemAmount, routeId: routeId, loanAsset: _loanAsset(routeId), loanAmount: funding.loanAmount });
    }

    /// @dev Returns the underlying a pair would pay for `redeemAmount`, or zero if it cannot take it.
    function _previewCandidate(Search memory search, Candidate memory candidate, uint256 redeemAmount) internal view returns (uint256) {
        if (redeemAmount < candidate.minimumRedemption) return 0;

        search.previews++;
        uint256 gasBefore = gasleft();
        // Legacy vaults can revert on low liquidity. Skip only this pair at this size.
        try IRedemptionHandler(search.handler).previewRedeem(candidate.pair, redeemAmount) returns (uint256 underlyingAmount, uint256 collateralShares, uint256) {
            if (underlyingAmount == 0) return 0;
            if (!candidate.maxSharesLoaded) {
                candidate.maxShares = _maxRedeemableCollateral(candidate.pair, IResupplyPair(candidate.pair));
                candidate.maxSharesLoaded = true;
            }
            if (collateralShares > candidate.maxShares) return 0;
            search.previewsUsable++;
            return underlyingAmount;
        } catch {
            // Reject a direct call that exhausted its gas. Failures further down the call chain
            // may still return gas through the handler and count as an incomplete search.
            require(gasleft() > gasBefore / 64, "out of gas");
            search.previewsReverted++;
            return 0;
        }
    }

    /// @notice Returns the most profitable pair and route among successful previews.
    /// @dev Profit is crvUSD-denominated. Loan amount is returned in the loan asset's native units.
    function isProfitable(uint256 notionalWad) external view override returns (address bestPair, uint256 expectedProfit, uint256 redeemAmount, uint8 routeId, address loanAsset, uint256 loanAmount) {
        if (notionalWad == 0) return (address(0), 0, 0, ROUTE_NONE, address(0), 0);

        Search memory search = _loadSearch();
        BestQuote memory best;
        // Ties go to the lower route ID, then to the earlier registry pair.
        for (uint8 route = ROUTE_CRVUSD_TO_CRVUSD; route <= ROUTE_USDC_TO_FRXUSD; route++) {
            best = _better(best, _quoteRoute(search, route, notionalWad));
        }

        return (best.pair, best.expectedProfit, best.redeemAmount, best.routeId, best.loanAsset, best.loanAmount);
    }

    /// @dev Quotes the loan, acquired reUSD and settlement for one route at a stablecoin notional.
    function _quoteFunding(uint8 routeId, uint256 notionalWad) internal view returns (FundingQuote memory funding) {
        if (routeId == ROUTE_USDC_TO_FRXUSD) {
            IFrxUsd frxUsdToken = IFrxUsd(frxUsd);
            uint256 usdcLoanAmount = notionalWad / USDC_WAD_SCALE;
            if (frxUsdToken.isPaused() || usdcLoanAmount == 0 || IERC20(usdc).balanceOf(morpho) < usdcLoanAmount || IERC4626(frxUsdCustodian).maxDeposit(address(this)) < usdcLoanAmount || !frxUsdToken.minters(frxUsdCustodian)) return funding;

            uint256 usdcRedeemAmount = _quoteAcquisition(ROUTE_USDC_TO_FRXUSD, usdcLoanAmount);
            if (usdcRedeemAmount == 0) return funding;

            uint256 frxUsdForRepayment = IERC4626(frxUsdCustodian).previewWithdraw(usdcLoanAmount);
            return FundingQuote({ available: frxUsdForRepayment != 0, routeId: routeId, loanAmount: usdcLoanAmount, redeemAmount: usdcRedeemAmount, settlementAmount: frxUsdForRepayment });
        }

        IERC3156FlashLender crvLender = IERC3156FlashLender(crvUsdFlashLender);
        if (crvLender.maxFlashLoan(crvUsd) < notionalWad) return funding;
        if (routeId == ROUTE_CRVUSD_TO_FRXUSD && IFrxUsd(frxUsd).isPaused()) return funding;

        uint256 redeemAmount = _quoteAcquisition(routeId, notionalWad);
        if (redeemAmount == 0) return funding;
        return FundingQuote({ available: true, routeId: routeId, loanAmount: notionalWad, redeemAmount: redeemAmount, settlementAmount: notionalWad + crvLender.flashFee(crvUsd, notionalWad) });
    }

    function _maxRedeemableCollateral(address pairAddress, IResupplyPair pair) internal view returns (uint256) {
        uint256 pid = pair.convexPid();
        if (pid == 0) return IERC4626(pair.collateral()).maxRedeem(pairAddress);

        (,, address gauge,,,) = IConvexStaking(convexBooster).poolInfo(pid);
        uint256 maxRedeem = IERC4626(pair.collateral()).maxRedeem(gauge);
        uint256 totalCollateral = pair.totalCollateral();
        return totalCollateral < maxRedeem ? totalCollateral : maxRedeem;
    }

    function _quoteProfit(FundingQuote memory funding, uint256 underlyingAmount) internal view returns (uint256) {
        if (funding.routeId == ROUTE_USDC_TO_FRXUSD) {
            if (underlyingAmount <= funding.settlementAmount) return 0;
            return ICurveExchange(crvUsdFrxUsdPool).get_dy(frxUsdIndexFrxPool, crvUsdIndexFrxPool, underlyingAmount - funding.settlementAmount);
        }

        uint256 crvUsdProceeds = underlyingAmount;
        if (funding.routeId == ROUTE_CRVUSD_TO_FRXUSD) {
            crvUsdProceeds = ICurveExchange(crvUsdFrxUsdPool).get_dy(frxUsdIndexFrxPool, crvUsdIndexFrxPool, underlyingAmount);
        }
        if (crvUsdProceeds <= funding.settlementAmount) return 0;
        return crvUsdProceeds - funding.settlementAmount;
    }

    function onFlashLoan(address initiator, address token, uint256 amount, uint256 fee, bytes calldata data) external override returns (bytes32) {
        _requireActiveCallback();

        CallbackData memory callbackData = abi.decode(data, (CallbackData));
        require(callbackData.routeId == ROUTE_CRVUSD_TO_CRVUSD || callbackData.routeId == ROUTE_CRVUSD_TO_FRXUSD, "invalid callback route");
        (address expectedAsset, address expectedLender,) = _routeConfiguration(callbackData.routeId);
        require(msg.sender == expectedLender, "invalid callback caller");
        require(initiator == address(this), "invalid initiator");
        require(token == expectedAsset, "invalid token");
        require(callbackData.loanAmount == amount, "invalid callback amount");
        _consumeCallback(data);
        _handleFlashCallback(callbackData, fee);
        return FLASH_CALLBACK_SUCCESS;
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external override {
        _requireActiveCallback();

        CallbackData memory callbackData = abi.decode(data, (CallbackData));
        require(callbackData.routeId == ROUTE_USDC_TO_FRXUSD, "invalid callback route");
        (, address expectedLender,) = _routeConfiguration(callbackData.routeId);
        require(msg.sender == expectedLender, "invalid callback caller");
        require(callbackData.loanAmount == assets, "invalid callback amount");
        _consumeCallback(data);
        _handleFlashCallback(callbackData, 0);
    }

    function _handleFlashCallback(CallbackData memory data, uint256 flashFee) internal {
        require(data.loanAmount != 0, "invalid loan amount");
        require(data.minProfit != 0, "invalid min profit");

        IResupplyPair pair = IResupplyPair(data.pair);
        (address loanAsset,, address pairUnderlying) = _routeConfiguration(data.routeId);
        require(pair.underlying() == pairUnderlying, "incompatible pair");

        uint256 reusdOut = _acquireReusd(data.routeId, data.loanAmount, data.minReusdFromSwap);
        require(reusdOut >= data.minReusdFromSwap, "insufficient reusd");
        require(reusdOut >= pair.minimumRedemption(), "redeem below min");

        uint256 underlyingOut = IRedemptionHandler(_redemptionHandler()).redeemFromPair(data.pair, reusdOut, data.maxFeePct, address(this), true);

        uint256 crvProceeds;
        if (data.routeId == ROUTE_CRVUSD_TO_CRVUSD) {
            crvProceeds = underlyingOut;
        } else if (data.routeId == ROUTE_CRVUSD_TO_FRXUSD) {
            crvProceeds = _swapFrxToCrv(underlyingOut);
        } else {
            uint256 frxBurned = IERC4626(frxUsdCustodian).withdraw(data.loanAmount, address(this), address(this));
            require(underlyingOut >= frxBurned, "insufficient frxusd");

            uint256 frxSurplus = underlyingOut - frxBurned;
            if (frxSurplus != 0) crvProceeds = _swapFrxToCrv(frxSurplus);
        }

        uint256 profit;
        if (data.routeId == ROUTE_USDC_TO_FRXUSD) {
            require(crvProceeds >= data.minProfit, "not profitable");
            profit = crvProceeds;
        } else {
            uint256 totalOwed = data.loanAmount + flashFee;
            require(crvProceeds >= totalOwed + data.minProfit, "not profitable");
            IERC20(crvUsd).safeTransfer(crvUsdFlashLender, totalOwed);
            profit = crvProceeds - totalOwed;
        }

        executionCount++;
        LAST_PROFIT_SLOT.asUint256().tstore(profit);
        IERC20(crvUsd).safeTransfer(treasury, profit);
        emit RedemptionExecuted(data.caller, data.pair, data.routeId, loanAsset, data.loanAmount, reusdOut, profit);
    }

    function _requireActiveCallback() internal view {
        require(_reentrancyGuardEntered() && activeCallbackHash != bytes32(0), "inactive callback");
    }

    function _consumeCallback(bytes calldata data) internal {
        require(keccak256(data) == activeCallbackHash, "invalid callback data");
        activeCallbackHash = bytes32(0);
    }

    function _quoteAcquisition(uint8 routeId, uint256 amount) internal view returns (uint256) {
        if (routeId == ROUTE_CRVUSD_TO_CRVUSD) {
            uint256 shares = IERC4626(sCrvUsd).previewDeposit(amount);
            if (shares == 0) return 0;
            return ICurveExchange(reusdScrvPool).get_dy(scrvIndex, reusdIndexScrv, shares);
        }

        uint256 frxAmount;
        if (routeId == ROUTE_CRVUSD_TO_FRXUSD) {
            frxAmount = ICurveExchange(crvUsdFrxUsdPool).get_dy(crvUsdIndexFrxPool, frxUsdIndexFrxPool, amount);
        } else if (routeId == ROUTE_USDC_TO_FRXUSD) {
            frxAmount = IERC4626(frxUsdCustodian).previewDeposit(amount);
        } else {
            revert("unsupported route");
        }
        if (frxAmount == 0) return 0;

        uint256 sfrxOut = ICurveExchange(frxusdSfrxusdPool).get_dy(frxusdIndexFraxPool, sfrxusdIndexFraxPool, frxAmount);
        if (sfrxOut == 0) return 0;
        return ICurveExchange(reusdSfrxPool).get_dy(sfrxIndex, reusdIndexSfrx, sfrxOut);
    }

    function _acquireReusd(uint8 routeId, uint256 amount, uint256 minReusdFromSwap) internal returns (uint256) {
        if (routeId == ROUTE_CRVUSD_TO_CRVUSD) {
            uint256 shares = IERC4626(sCrvUsd).deposit(amount, address(this));
            return ICurveExchange(reusdScrvPool).exchange(scrvIndex, reusdIndexScrv, shares, minReusdFromSwap, address(this));
        }

        uint256 frxAmount;
        if (routeId == ROUTE_CRVUSD_TO_FRXUSD) {
            frxAmount = ICurveExchange(crvUsdFrxUsdPool).exchange(crvUsdIndexFrxPool, frxUsdIndexFrxPool, amount, 0, address(this));
        } else if (routeId == ROUTE_USDC_TO_FRXUSD) {
            frxAmount = IERC4626(frxUsdCustodian).deposit(amount, address(this));
        } else {
            revert("unsupported route");
        }

        uint256 sfrxOut = ICurveExchange(frxusdSfrxusdPool).exchange(frxusdIndexFraxPool, sfrxusdIndexFraxPool, frxAmount, 0, address(this));
        return ICurveExchange(reusdSfrxPool).exchange(sfrxIndex, reusdIndexSfrx, sfrxOut, minReusdFromSwap, address(this));
    }

    function _swapFrxToCrv(uint256 amount) internal returns (uint256) {
        return ICurveExchange(crvUsdFrxUsdPool).exchange(frxUsdIndexFrxPool, crvUsdIndexFrxPool, amount, 0, address(this));
    }

    function _loanAsset(uint8 routeId) internal pure returns (address) {
        if (routeId == ROUTE_CRVUSD_TO_CRVUSD || routeId == ROUTE_CRVUSD_TO_FRXUSD) {
            return crvUsd;
        }
        if (routeId == ROUTE_USDC_TO_FRXUSD) return usdc;
        revert("unsupported route");
    }

    function _routeConfiguration(uint8 routeId) internal pure returns (address loanAsset, address lender, address pairUnderlying) {
        if (routeId == ROUTE_CRVUSD_TO_CRVUSD) {
            return (crvUsd, crvUsdFlashLender, crvUsd);
        }
        if (routeId == ROUTE_CRVUSD_TO_FRXUSD) {
            return (crvUsd, crvUsdFlashLender, frxUsd);
        }
        if (routeId == ROUTE_USDC_TO_FRXUSD) {
            return (usdc, morpho, frxUsd);
        }
        revert("unsupported route");
    }

    function sweep(address token, address to, uint256 amount) external onlyOwnerOrManager {
        require(to != address(0), "invalid recipient");
        IERC20(token).safeTransfer(to, amount);
        emit Swept(token, to, amount);
    }

    function _redemptionHandler() internal view returns (address) {
        return IResupplyRegistry(registry).redemptionHandler();
    }

    // Approve current RH. Useful if address changes.
    function approveRH() public onlyOwnerOrManager {
        IERC20(reusd).forceApprove(_redemptionHandler(), type(uint256).max);
    }

    function _setApprovals(uint256 amount) internal {
        IERC20(crvUsd).forceApprove(sCrvUsd, amount);
        IERC20(sCrvUsd).forceApprove(reusdScrvPool, amount);
        IERC20(reusd).forceApprove(reusdScrvPool, amount);

        IERC20(frxUsd).forceApprove(frxusdSfrxusdPool, amount);
        IERC20(sFrxUsd).forceApprove(reusdSfrxPool, amount);
        IERC20(reusd).forceApprove(reusdSfrxPool, amount);
        IERC20(sFrxUsd).forceApprove(frxusdSfrxusdPool, amount);
        IERC20(crvUsd).forceApprove(crvUsdFrxUsdPool, amount);
        IERC20(frxUsd).forceApprove(crvUsdFrxUsdPool, amount);

        IERC20(usdc).forceApprove(frxUsdCustodian, amount);
        IERC20(frxUsd).forceApprove(frxUsdCustodian, amount);
        IERC20(usdc).forceApprove(morpho, amount);

        IERC20(reusd).forceApprove(_redemptionHandler(), amount);
    }
}
