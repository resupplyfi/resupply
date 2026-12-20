// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IGuardianUpgradeable {
    event GuardianSet(address indexed newGuardian);
    event PairPaused(address indexed pair);
    event PairSoftPaused(address indexed pair, uint256 previousBorrowLimit);
    event GuardedRegistryKeySet(string key, bool indexed guarded);

    struct Permissions {
        bool pauseAllPairs;
        bool cancelProposal;
        bool updateProposalDescription;
        bool setRegistryAddress;
        bool revokeSwapperApprovals;
        bool pauseIPWithdrawals;
        bool cancelRamp;
        bool updateRedemptionGuardSettings;
        bool setRateCalculator;
        bool softPausePair;
    }

    function registry() external view returns (address);
    function SOFT_PAUSE_BORROW_LIMIT() external view returns (uint256);
    function guardian() external view returns (address);
    function viewPermissions() external view returns (Permissions memory);
    function hasPermission(address target, bytes4 selector) external view returns (bool);
    function guardedRegistryKeys(string memory key) external view returns (bool);
    function pauseIPWithdrawals() external;
    function cancelRamp(address _pair) external;
    function initialize(address _guardian) external;

    function pauseAllPairs() external;
    function pausePair(address pair) external;
    function softPausePair(address pair) external;
    function cancelProposal(uint256 proposalId) external;
    function updateProposalDescription(uint256 proposalId, string calldata newDescription) external;
    function setRegistryAddress(string memory _key, address _address) external;
    function setGuardian(address _guardian) external;
    function recoverERC20(address _token) external;
    function revokeSwapperApprovals(string calldata key) external;
    function setGuardedRegistryKey(string memory _key, bool _guarded) external;
    function updateRedemptionGuardSettings(bool guardEnabled, uint256 priceThreshold) external;
    function setRateCalculator(address _pair, address _rateCalculator, bool _updateInterest) external;
}
