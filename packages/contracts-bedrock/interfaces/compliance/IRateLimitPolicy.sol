// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { BridgeHookTypes } from "src/libraries/BridgeHookTypes.sol";
import { IComplianceModule } from "interfaces/compliance/IComplianceModule.sol";
import { IPolicy } from "interfaces/compliance/IPolicy.sol";

interface IRateLimitPolicy is IPolicy {
    struct Limit {
        uint104 max;
        uint104 used;
        uint48 updatedAt;
    }

    struct InitialLimit {
        address asset;
        uint104 max;
    }

    error RateLimitPolicy_LimitExceeded(address asset, uint256 amount, uint256 available);
    error RateLimitPolicy_Unauthorized();
    error RateLimitPolicy_NoHeldItems();
    error RateLimitPolicy_ZeroAddress();
    error RateLimitPolicy_ZeroPeriod();
    error RateLimitPolicy_OwnershipNotRenounceable();
    error OwnableUnauthorizedAccount(address account);
    error OwnableInvalidOwner(address owner);

    event LimitSet(address indexed asset, uint256 max);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    function version() external view returns (string memory);
    function period() external view returns (uint256 period_);
    function limits(address _asset) external view returns (Limit memory limit_);
    function available(address _asset) external view returns (uint256 available_);

    function screenDeposit(BridgeHookTypes.Item calldata, Parties calldata) external view override returns (bool pass_);
    function screenWithdrawal(
        BridgeHookTypes.Item calldata _item,
        Parties calldata,
        uint64,
        uint256
    )
        external
        override
        returns (bool pass_);
    function screenRelease(
        BridgeHookTypes.Item calldata,
        Parties calldata,
        uint64
    )
        external
        view
        override
        returns (bool);

    function setLimit(address _asset, uint104 _max) external;

    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function transferOwnership(address newOwner) external; // nosemgrep
    function acceptOwnership() external;
    function renounceOwnership() external pure;

    function __constructor__(
        IComplianceModule _module,
        address _owner,
        uint256 _period,
        InitialLimit[] memory _initialLimits
    )
        external;
}
