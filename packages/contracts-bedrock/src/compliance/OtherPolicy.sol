// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

// Contracts
import { Ownable } from "@openzeppelin/contracts-v5/access/Ownable.sol";
import { Ownable2Step } from "@openzeppelin/contracts-v5/access/Ownable2Step.sol";

// Libraries
import { AddressAliasHelper } from "src/vendor/AddressAliasHelper.sol";
import { BridgeHookTypes } from "src/libraries/BridgeHookTypes.sol";
import { Hashing } from "src/libraries/Hashing.sol";
import { Types } from "src/libraries/Types.sol";

// Interfaces
import { IComplianceModule } from "interfaces/compliance/IComplianceModule.sol";
import { IPolicy } from "interfaces/compliance/IPolicy.sol";
import { ISemver } from "interfaces/universal/ISemver.sol";

/// @title OtherPolicy
/// @notice A ComplianceModule policy that limits deposits and withdrawal finalization to an
///         allowlist. It only passes or reverts, so the module never holds an item.
///         The hook does not receive the Portal's caller, so allowlisted addresses finalize
///         withdrawals through this contract. It approves the withdrawal for the duration of its
///         call to the Portal, and a finalization sent straight to the Portal reverts.
///         The owner adds and removes addresses.
contract OtherPolicy is Ownable2Step, ISemver {
    /// @notice Semantic version.
    /// @custom:semver 1.0.0
    string public constant version = "1.0.0";

    /// @notice Transient storage slot with the hash of the withdrawal that an allowlisted caller
    ///         is finalizing through this contract.
    ///         Equal to bytes32(uint256(keccak256("otherpolicy.approvedwithdrawal")) - 1)
    bytes32 internal constant APPROVED_WITHDRAWAL_SLOT =
        0xa26cef43fb08ff362a9dcd7a55635c639822993751ffad9af50da16193e2b95d;

    /// @notice The module this policy screens for.
    // nosemgrep: sol-safety-no-immutable-variables
    IComplianceModule internal immutable MODULE;

    /// @notice Addresses that can deposit and finalize withdrawals.
    mapping(address => bool) public allowlisted;

    /// @notice Thrown when the Portal's caller on a deposit is not allowlisted.
    error OtherPolicy_DepositorNotAllowed();

    /// @notice Thrown when a withdrawal is finalized by an address that is not allowlisted, or
    ///         without going through this contract.
    error OtherPolicy_WithdrawerNotAllowed();

    /// @notice Thrown when the caller is not the module.
    error OtherPolicy_Unauthorized();

    /// @notice Thrown when the module asks to release an item. This policy never holds one.
    error OtherPolicy_NoHeldItems();

    /// @notice Thrown when the module address is zero.
    error OtherPolicy_ZeroAddress();

    /// @notice Thrown when any caller tries to renounce ownership.
    error OtherPolicy_OwnershipNotRenounceable();

    /// @notice Emitted when an address's allowlist status is set.
    /// @param account     The address.
    /// @param allowlisted Whether the address is on the allowlist.
    event AllowlistUpdated(address indexed account, bool allowlisted);

    /// @notice Emitted when an allowlisted caller finalizes a withdrawal through this contract.
    /// @param withdrawalHash The hash of the withdrawal.
    /// @param caller         The allowlisted caller.
    event WithdrawalApproved(bytes32 indexed withdrawalHash, address indexed caller);

    /// @param _module    The module this policy serves.
    /// @param _owner     The address that can add and remove allowlisted addresses.
    /// @param _allowlist The initial allowlist.
    constructor(IComplianceModule _module, address _owner, address[] memory _allowlist) Ownable(_owner) {
        if (address(_module) == address(0)) revert OtherPolicy_ZeroAddress();

        MODULE = _module;
        _updateAllowlist(_allowlist, true);
    }

    /// @notice Returns the module this policy serves.
    function module() external view returns (IComplianceModule module_) {
        module_ = MODULE;
    }

    /// @notice Finalizes a withdrawal through the Portal with the caller's own proof. Only
    ///         allowlisted addresses can call.
    /// @param _tx Withdrawal transaction to finalize.
    function finalizeWithdrawalTransaction(Types.WithdrawalTransaction calldata _tx) external {
        _finalize(_tx, msg.sender);
    }

    /// @notice Finalizes a withdrawal through the Portal with the proof of `_proofSubmitter`.
    ///         Only allowlisted addresses can call.
    /// @param _tx             Withdrawal transaction to finalize.
    /// @param _proofSubmitter Address of the proof submitter.
    function finalizeWithdrawalTransactionExternalProof(
        Types.WithdrawalTransaction calldata _tx,
        address _proofSubmitter
    )
        external
    {
        _finalize(_tx, _proofSubmitter);
    }

    /// @notice Screens a deposit. Passes when the Portal's caller is allowlisted and reverts
    ///         otherwise. Only the module can call. The Portal does not call the hook for its
    ///         ProxyAdmin owner.
    /// @param _item The deposit item.
    /// @return pass_ Always true.
    function screenDeposit(
        BridgeHookTypes.Item calldata _item,
        IPolicy.Parties calldata
    )
        external
        view
        returns (bool pass_)
    {
        _assertOnlyModule();

        // The Portal aliases the sender of a deposit when the sender is a contract.
        address caller = _item.aliased ? AddressAliasHelper.undoL1ToL2Alias(_item.from) : _item.from;
        if (!allowlisted[caller]) revert OtherPolicy_DepositorNotAllowed();
        pass_ = true;
    }

    /// @notice Screens a withdrawal at finalization. Passes only the withdrawal that an
    ///         allowlisted caller is finalizing through this contract, and reverts otherwise, so
    ///         the withdrawal stays finalizable. Only the module can call.
    /// @param _item The withdrawal item.
    /// @return pass_ Always true.
    function screenWithdrawal(
        BridgeHookTypes.Item calldata _item,
        IPolicy.Parties calldata,
        uint64,
        uint256
    )
        external
        returns (bool pass_)
    {
        _assertOnlyModule();

        // The Portal builds the item from the withdrawal transaction, field by field.
        bytes32 withdrawalHash = Hashing.hashWithdrawal(
            Types.WithdrawalTransaction({
                nonce: _item.nonce,
                sender: _item.from,
                target: _item.to,
                value: _item.ethAmount,
                gasLimit: _item.gasLimit,
                data: _item.data
            })
        );
        if (withdrawalHash != _approvedWithdrawal()) revert OtherPolicy_WithdrawerNotAllowed();

        // One finalization per approval.
        _setApprovedWithdrawal(bytes32(0));
        pass_ = true;
    }

    /// @notice Reverts. This policy never holds an item, so the module has nothing to release.
    ///         Only the module can call.
    function screenRelease(
        BridgeHookTypes.Item calldata,
        IPolicy.Parties calldata,
        uint64
    )
        external
        view
        returns (bool)
    {
        _assertOnlyModule();
        revert OtherPolicy_NoHeldItems();
    }

    /// @notice Adds addresses to the allowlist. Only the owner can call. Only list accounts that
    ///         act for themselves, such as EOAs and Safes. A listed contract that calls for
    ///         others, such as the L1CrossDomainMessenger or Multicall3, lets anyone deposit and
    ///         finalize through it.
    /// @param _accounts The addresses to add.
    function addToAllowlist(address[] calldata _accounts) external onlyOwner {
        _updateAllowlist(_accounts, true);
    }

    /// @notice Removes addresses from the allowlist. Only the owner can call.
    /// @param _accounts The addresses to remove.
    function removeFromAllowlist(address[] calldata _accounts) external onlyOwner {
        _updateAllowlist(_accounts, false);
    }

    /// @notice Prevents renunciation so the owner can always change the allowlist.
    function renounceOwnership() public pure override {
        revert OtherPolicy_OwnershipNotRenounceable();
    }

    /// @notice Approves a withdrawal for the duration of the Portal call and finalizes it.
    /// @param _tx             Withdrawal transaction to finalize.
    /// @param _proofSubmitter Address of the proof submitter.
    function _finalize(Types.WithdrawalTransaction calldata _tx, address _proofSubmitter) internal {
        if (!allowlisted[msg.sender]) revert OtherPolicy_WithdrawerNotAllowed();

        bytes32 withdrawalHash = Hashing.hashWithdrawal(_tx);
        _setApprovedWithdrawal(withdrawalHash);
        emit WithdrawalApproved(withdrawalHash, msg.sender);
        MODULE.portal().finalizeWithdrawalTransactionExternalProof(_tx, _proofSubmitter);

        // Screening clears the approval. A disabled module or a removed hook skips screening,
        // so clear it here as well.
        _setApprovedWithdrawal(bytes32(0));
    }

    /// @notice Sets the allowlist status of each address.
    /// @param _accounts    The addresses.
    /// @param _allowlisted Whether the addresses are on the allowlist.
    function _updateAllowlist(address[] memory _accounts, bool _allowlisted) internal {
        for (uint256 i = 0; i < _accounts.length; i++) {
            allowlisted[_accounts[i]] = _allowlisted;
            emit AllowlistUpdated(_accounts[i], _allowlisted);
        }
    }

    /// @notice Reverts unless the caller is the module.
    function _assertOnlyModule() internal view {
        if (msg.sender != address(MODULE)) revert OtherPolicy_Unauthorized();
    }

    /// @notice Returns the hash of the withdrawal approved in this transaction, or zero.
    /// @return withdrawalHash_ The approved withdrawal hash.
    function _approvedWithdrawal() internal view returns (bytes32 withdrawalHash_) {
        bytes32 slot = APPROVED_WITHDRAWAL_SLOT;
        assembly {
            withdrawalHash_ := tload(slot)
        }
    }

    /// @notice Sets the hash of the withdrawal approved in this transaction.
    /// @param _withdrawalHash The withdrawal hash, or zero to clear the approval.
    function _setApprovedWithdrawal(bytes32 _withdrawalHash) internal {
        bytes32 slot = APPROVED_WITHDRAWAL_SLOT;
        assembly {
            tstore(slot, _withdrawalHash)
        }
    }
}
