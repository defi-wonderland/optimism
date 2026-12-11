// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { BridgeHookTypes } from "src/libraries/BridgeHookTypes.sol";
import { Types } from "src/libraries/Types.sol";
import { IComplianceModule } from "interfaces/compliance/IComplianceModule.sol";
import { IPolicy } from "interfaces/compliance/IPolicy.sol";

interface IOtherPolicy is IPolicy {
    error OtherPolicy_DepositorNotAllowed();
    error OtherPolicy_WithdrawerNotAllowed();
    error OtherPolicy_Unauthorized();
    error OtherPolicy_NoHeldItems();
    error OtherPolicy_ZeroAddress();
    error OtherPolicy_OwnershipNotRenounceable();
    error OwnableUnauthorizedAccount(address account);
    error OwnableInvalidOwner(address owner);

    event AllowlistUpdated(address indexed account, bool allowlisted);
    event WithdrawalApproved(bytes32 indexed withdrawalHash, address indexed caller);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    function version() external view returns (string memory);
    function module() external view returns (IComplianceModule module_);
    function allowlisted(address) external view returns (bool);

    function finalizeWithdrawalTransaction(Types.WithdrawalTransaction calldata _tx) external;
    function finalizeWithdrawalTransactionExternalProof(
        Types.WithdrawalTransaction calldata _tx,
        address _proofSubmitter
    )
        external;

    function screenDeposit(
        BridgeHookTypes.Item calldata _item,
        Parties calldata
    )
        external
        view
        override
        returns (bool pass_);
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

    function addToAllowlist(address[] calldata _accounts) external;
    function removeFromAllowlist(address[] calldata _accounts) external;

    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function transferOwnership(address newOwner) external; // nosemgrep
    function acceptOwnership() external;
    function renounceOwnership() external pure;

    function __constructor__(IComplianceModule _module, address _owner, address[] memory _allowlist) external;
}
