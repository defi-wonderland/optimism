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

    event AllowlistUpdated(address indexed account, bool allowlisted);
    event WithdrawalApproved(bytes32 indexed withdrawalHash, address indexed caller);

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

    function __constructor__(IComplianceModule _module, address[] memory _allowlist) external;
}
