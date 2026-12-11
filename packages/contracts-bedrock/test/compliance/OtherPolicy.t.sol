// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

// Testing
import { Test } from "test/setup/Test.sol";

// Scripts
import { DeployUtils } from "scripts/libraries/DeployUtils.sol";

// Libraries
import { AddressAliasHelper } from "src/vendor/AddressAliasHelper.sol";
import { BridgeHookTypes } from "src/libraries/BridgeHookTypes.sol";
import { Hashing } from "src/libraries/Hashing.sol";
import { Types } from "src/libraries/Types.sol";

// Interfaces
import { IComplianceModule } from "interfaces/compliance/IComplianceModule.sol";
import { IOtherPolicy } from "interfaces/compliance/IOtherPolicy.sol";
import { IPolicy } from "interfaces/compliance/IPolicy.sol";

/// @title OtherPolicy_ModulePortal_Harness
/// @notice Stands in for both the module and the Portal. Its finalization screens the withdrawal
///         with the policy, as the Portal does through the module.
contract OtherPolicy_ModulePortal_Harness {
    IPolicy internal policy;
    bool internal screenOther;
    bool internal screenTwice;

    /// @notice The proof submitter of the last finalization.
    address public lastProofSubmitter;

    function setPolicy(IPolicy _policy) external {
        policy = _policy;
    }

    /// @notice Makes finalization screen a different withdrawal than the one it was given.
    function setScreenOther(bool _screenOther) external {
        screenOther = _screenOther;
    }

    /// @notice Makes finalization screen the same withdrawal twice.
    function setScreenTwice(bool _screenTwice) external {
        screenTwice = _screenTwice;
    }

    /// @notice The policy reads the Portal from the module.
    function portal() external view returns (address) {
        return address(this);
    }

    function finalizeWithdrawalTransactionExternalProof(
        Types.WithdrawalTransaction memory _tx,
        address _proofSubmitter
    )
        external
    {
        lastProofSubmitter = _proofSubmitter;
        if (screenOther) _tx.nonce++;
        screenWithdrawal(_tx);
        if (screenTwice) screenWithdrawal(_tx);
    }

    /// @notice Calls the policy as the module, with the item the Portal builds for a withdrawal.
    function screenWithdrawal(Types.WithdrawalTransaction memory _tx) public returns (bool) {
        IPolicy.Parties memory parties;
        return policy.screenWithdrawal(
            BridgeHookTypes.Item({
                direction: BridgeHookTypes.Direction.Withdrawal,
                asset: BridgeHookTypes.Asset.ETH,
                from: _tx.sender,
                aliased: false,
                to: _tx.target,
                ethAmount: _tx.value,
                l2Value: 0,
                gasLimit: _tx.gasLimit,
                isCreation: false,
                data: _tx.data,
                nonce: _tx.nonce
            }),
            parties,
            0,
            0
        );
    }
}

/// @title OtherPolicy_TestInit
/// @notice Deploys the policy with a harness that stands in for the module and the Portal.
abstract contract OtherPolicy_TestInit is Test {
    event AllowlistUpdated(address indexed account, bool allowlisted);
    event WithdrawalApproved(bytes32 indexed withdrawalHash, address indexed caller);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    address internal owner = makeAddr("owner");
    address internal allowlisted = makeAddr("allowlisted");
    address internal stranger = makeAddr("stranger");
    address internal prover = makeAddr("prover");
    address internal l2Sender = makeAddr("l2Sender");
    address internal recipient = makeAddr("recipient");

    OtherPolicy_ModulePortal_Harness internal harness;
    IOtherPolicy internal policy;

    function setUp() public virtual {
        harness = new OtherPolicy_ModulePortal_Harness();
        policy = _deploy(IComplianceModule(address(harness)), owner, _one(allowlisted));
        harness.setPolicy(IPolicy(address(policy)));
    }

    function _deploy(
        IComplianceModule _module,
        address _owner,
        address[] memory _allowlist
    )
        internal
        returns (IOtherPolicy policy_)
    {
        policy_ = IOtherPolicy(
            DeployUtils.create1({
                _name: "OtherPolicy",
                _args: DeployUtils.encodeConstructor(
                    abi.encodeCall(IOtherPolicy.__constructor__, (_module, _owner, _allowlist))
                )
            })
        );
    }

    function _one(address _account) internal pure returns (address[] memory accounts_) {
        accounts_ = new address[](1);
        accounts_[0] = _account;
    }

    function _depositItem(address _from, bool _aliased) internal pure returns (BridgeHookTypes.Item memory item_) {
        item_.direction = BridgeHookTypes.Direction.Deposit;
        item_.from = _from;
        item_.aliased = _aliased;
    }

    function _withdrawal() internal view returns (Types.WithdrawalTransaction memory) {
        return Types.WithdrawalTransaction({
            nonce: 1, sender: l2Sender, target: recipient, value: 1 ether, gasLimit: 100_000, data: hex""
        });
    }

    function _parties() internal pure returns (IPolicy.Parties memory parties_) { }
}

/// @title OtherPolicy_Constructor_Test
/// @notice Tests the constructor of the `OtherPolicy` contract.
contract OtherPolicy_Constructor_Test is OtherPolicy_TestInit {
    /// @notice Tests that the constructor sets the module, the owner and the allowlist, and emits
    ///         an event per allowlisted address.
    function test_constructor_succeeds() external {
        address[] memory allowlist = new address[](2);
        allowlist[0] = allowlisted;
        allowlist[1] = prover;
        address expected = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));

        vm.expectEmit(expected);
        emit OwnershipTransferred(address(0), owner);
        vm.expectEmit(expected);
        emit AllowlistUpdated(allowlisted, true);
        vm.expectEmit(expected);
        emit AllowlistUpdated(prover, true);

        IOtherPolicy deployed = _deploy(IComplianceModule(address(harness)), owner, allowlist);

        assertEq(address(deployed), expected);
        assertEq(address(deployed.module()), address(harness));
        assertEq(deployed.owner(), owner);
        assertTrue(deployed.allowlisted(allowlisted));
        assertTrue(deployed.allowlisted(prover));
        assertFalse(deployed.allowlisted(stranger));
    }

    /// @notice Tests that the constructor reverts when the module is the zero address.
    function test_constructor_zeroModule_reverts() external {
        vm.expectRevert(IOtherPolicy.OtherPolicy_ZeroAddress.selector);
        _deploy(IComplianceModule(address(0)), owner, _one(allowlisted));
    }

    /// @notice Tests that the constructor reverts when the owner is the zero address.
    function test_constructor_zeroOwner_reverts() external {
        vm.expectRevert(bytes.concat(IOtherPolicy.OwnableInvalidOwner.selector, abi.encode(address(0))));
        _deploy(IComplianceModule(address(harness)), address(0), _one(allowlisted));
    }
}

/// @title OtherPolicy_ScreenDeposit_Test
/// @notice Tests the `screenDeposit` function of the `OtherPolicy` contract.
contract OtherPolicy_ScreenDeposit_Test is OtherPolicy_TestInit {
    /// @notice Tests that a deposit from an allowlisted EOA passes.
    function test_screenDeposit_allowlistedSender_succeeds() external {
        vm.prank(address(harness));
        assertTrue(policy.screenDeposit(_depositItem(allowlisted, false), _parties()));
    }

    /// @notice Tests that a deposit from an allowlisted contract passes. The Portal aliases its
    ///         address, and the policy undoes the alias.
    function test_screenDeposit_aliasedAllowlistedSender_succeeds() external {
        BridgeHookTypes.Item memory item = _depositItem(AddressAliasHelper.applyL1ToL2Alias(allowlisted), true);
        vm.prank(address(harness));
        assertTrue(policy.screenDeposit(item, _parties()));
    }

    /// @notice Tests that a deposit from an address that is not allowlisted reverts.
    function testFuzz_screenDeposit_notAllowlisted_reverts(address _sender) external {
        vm.assume(_sender != allowlisted);

        vm.expectRevert(IOtherPolicy.OtherPolicy_DepositorNotAllowed.selector);
        vm.prank(address(harness));
        policy.screenDeposit(_depositItem(_sender, false), _parties());
    }

    /// @notice Tests that only the module can screen a deposit.
    function testFuzz_screenDeposit_notModule_reverts(address _caller) external {
        vm.assume(_caller != address(harness));

        vm.expectRevert(IOtherPolicy.OtherPolicy_Unauthorized.selector);
        vm.prank(_caller);
        policy.screenDeposit(_depositItem(allowlisted, false), _parties());
    }
}

/// @title OtherPolicy_FinalizeWithdrawalTransaction_Test
/// @notice Tests the `finalizeWithdrawalTransaction` function of the `OtherPolicy` contract.
contract OtherPolicy_FinalizeWithdrawalTransaction_Test is OtherPolicy_TestInit {
    /// @notice Tests that an allowlisted caller finalizes with its own proof and that the
    ///         withdrawal passes the screen.
    function test_finalizeWithdrawalTransaction_allowlisted_succeeds() external {
        vm.expectEmit(address(policy));
        emit WithdrawalApproved(Hashing.hashWithdrawal(_withdrawal()), allowlisted);

        vm.prank(allowlisted);
        policy.finalizeWithdrawalTransaction(_withdrawal());
        assertEq(harness.lastProofSubmitter(), allowlisted);
    }

    /// @notice Tests that a caller that is not allowlisted cannot finalize.
    function testFuzz_finalizeWithdrawalTransaction_notAllowlisted_reverts(address _caller) external {
        vm.assume(_caller != allowlisted);

        vm.expectRevert(IOtherPolicy.OtherPolicy_WithdrawerNotAllowed.selector);
        vm.prank(_caller);
        policy.finalizeWithdrawalTransaction(_withdrawal());
    }
}

/// @title OtherPolicy_FinalizeWithdrawalTransactionExternalProof_Test
/// @notice Tests the `finalizeWithdrawalTransactionExternalProof` function of the `OtherPolicy`
///         contract.
contract OtherPolicy_FinalizeWithdrawalTransactionExternalProof_Test is OtherPolicy_TestInit {
    /// @notice Tests that an allowlisted caller finalizes with another address's proof.
    function test_finalizeWithdrawalTransactionExternalProof_allowlisted_succeeds() external {
        vm.expectEmit(address(policy));
        emit WithdrawalApproved(Hashing.hashWithdrawal(_withdrawal()), allowlisted);

        vm.prank(allowlisted);
        policy.finalizeWithdrawalTransactionExternalProof(_withdrawal(), prover);
        assertEq(harness.lastProofSubmitter(), prover);
    }

    /// @notice Tests that a caller that is not allowlisted cannot finalize.
    function testFuzz_finalizeWithdrawalTransactionExternalProof_notAllowlisted_reverts(address _caller) external {
        vm.assume(_caller != allowlisted);

        vm.expectRevert(IOtherPolicy.OtherPolicy_WithdrawerNotAllowed.selector);
        vm.prank(_caller);
        policy.finalizeWithdrawalTransactionExternalProof(_withdrawal(), prover);
    }
}

/// @title OtherPolicy_ScreenWithdrawal_Test
/// @notice Tests the `screenWithdrawal` function of the `OtherPolicy` contract.
contract OtherPolicy_ScreenWithdrawal_Test is OtherPolicy_TestInit {
    /// @notice Tests that a withdrawal finalized without going through the policy reverts.
    function test_screenWithdrawal_notApproved_reverts() external {
        vm.expectRevert(IOtherPolicy.OtherPolicy_WithdrawerNotAllowed.selector);
        harness.screenWithdrawal(_withdrawal());
    }

    /// @notice Tests that the approval covers only the withdrawal the allowlisted caller passed.
    function test_screenWithdrawal_differentWithdrawal_reverts() external {
        harness.setScreenOther(true);
        vm.expectRevert(IOtherPolicy.OtherPolicy_WithdrawerNotAllowed.selector);
        vm.prank(allowlisted);
        policy.finalizeWithdrawalTransaction(_withdrawal());
    }

    /// @notice Tests that the approval is cleared once the withdrawal is screened, so it cannot
    ///         pass a second time in the same call.
    function test_screenWithdrawal_approvalUsed_reverts() external {
        harness.setScreenTwice(true);
        vm.expectRevert(IOtherPolicy.OtherPolicy_WithdrawerNotAllowed.selector);
        vm.prank(allowlisted);
        policy.finalizeWithdrawalTransaction(_withdrawal());
    }

    /// @notice Tests that only the module can screen a withdrawal.
    function testFuzz_screenWithdrawal_notModule_reverts(address _caller) external {
        vm.assume(_caller != address(harness));
        BridgeHookTypes.Item memory item;

        vm.expectRevert(IOtherPolicy.OtherPolicy_Unauthorized.selector);
        vm.prank(_caller);
        policy.screenWithdrawal(item, _parties(), 0, 0);
    }
}

/// @title OtherPolicy_ScreenRelease_Test
/// @notice Tests the `screenRelease` function of the `OtherPolicy` contract.
contract OtherPolicy_ScreenRelease_Test is OtherPolicy_TestInit {
    /// @notice Tests that a release always reverts, since the policy never holds an item.
    function test_screenRelease_nothingHeld_reverts() external {
        BridgeHookTypes.Item memory item;
        vm.expectRevert(IOtherPolicy.OtherPolicy_NoHeldItems.selector);
        vm.prank(address(harness));
        policy.screenRelease(item, _parties(), 0);
    }

    /// @notice Tests that only the module can screen a release.
    function testFuzz_screenRelease_notModule_reverts(address _caller) external {
        vm.assume(_caller != address(harness));
        BridgeHookTypes.Item memory item;

        vm.expectRevert(IOtherPolicy.OtherPolicy_Unauthorized.selector);
        vm.prank(_caller);
        policy.screenRelease(item, _parties(), 0);
    }
}

/// @title OtherPolicy_AddToAllowlist_Test
/// @notice Tests the `addToAllowlist` function of the `OtherPolicy` contract.
contract OtherPolicy_AddToAllowlist_Test is OtherPolicy_TestInit {
    /// @notice Tests that the owner adds addresses, and that an added address can finalize.
    function test_addToAllowlist_succeeds() external {
        address[] memory accounts = new address[](2);
        accounts[0] = stranger;
        accounts[1] = prover;

        vm.expectEmit(address(policy));
        emit AllowlistUpdated(stranger, true);
        vm.expectEmit(address(policy));
        emit AllowlistUpdated(prover, true);
        vm.prank(owner);
        policy.addToAllowlist(accounts);

        assertTrue(policy.allowlisted(stranger));
        assertTrue(policy.allowlisted(prover));

        vm.prank(stranger);
        policy.finalizeWithdrawalTransaction(_withdrawal());
        assertEq(harness.lastProofSubmitter(), stranger);
    }

    /// @notice Tests that only the owner can add addresses.
    function testFuzz_addToAllowlist_notOwner_reverts(address _caller) external {
        vm.assume(_caller != owner);

        vm.expectRevert(bytes.concat(IOtherPolicy.OwnableUnauthorizedAccount.selector, abi.encode(_caller)));
        vm.prank(_caller);
        policy.addToAllowlist(_one(stranger));
    }
}

/// @title OtherPolicy_RemoveFromAllowlist_Test
/// @notice Tests the `removeFromAllowlist` function of the `OtherPolicy` contract.
contract OtherPolicy_RemoveFromAllowlist_Test is OtherPolicy_TestInit {
    /// @notice Tests that the owner removes an address, which can then no longer finalize or
    ///         deposit.
    function test_removeFromAllowlist_succeeds() external {
        vm.expectEmit(address(policy));
        emit AllowlistUpdated(allowlisted, false);
        vm.prank(owner);
        policy.removeFromAllowlist(_one(allowlisted));

        assertFalse(policy.allowlisted(allowlisted));

        vm.expectRevert(IOtherPolicy.OtherPolicy_WithdrawerNotAllowed.selector);
        vm.prank(allowlisted);
        policy.finalizeWithdrawalTransaction(_withdrawal());

        vm.expectRevert(IOtherPolicy.OtherPolicy_DepositorNotAllowed.selector);
        vm.prank(address(harness));
        policy.screenDeposit(_depositItem(allowlisted, false), _parties());
    }

    /// @notice Tests that only the owner can remove addresses.
    function testFuzz_removeFromAllowlist_notOwner_reverts(address _caller) external {
        vm.assume(_caller != owner);

        vm.expectRevert(bytes.concat(IOtherPolicy.OwnableUnauthorizedAccount.selector, abi.encode(_caller)));
        vm.prank(_caller);
        policy.removeFromAllowlist(_one(allowlisted));
    }
}

/// @title OtherPolicy_RenounceOwnership_Test
/// @notice Tests the `renounceOwnership` function of the `OtherPolicy` contract.
contract OtherPolicy_RenounceOwnership_Test is OtherPolicy_TestInit {
    /// @notice Tests that the owner cannot renounce ownership.
    function test_renounceOwnership_owner_reverts() external {
        vm.expectRevert(IOtherPolicy.OtherPolicy_OwnershipNotRenounceable.selector);
        vm.prank(owner);
        policy.renounceOwnership();
    }
}

/// @title OtherPolicy_TransferOwnership_Test
/// @notice Tests the `transferOwnership` function of the `OtherPolicy` contract.
contract OtherPolicy_TransferOwnership_Test is OtherPolicy_TestInit {
    /// @notice Tests that ownership moves in two steps.
    function test_transferOwnership_succeeds() external {
        address newOwner = makeAddr("newOwner");

        vm.expectEmit(address(policy));
        emit OwnershipTransferStarted(owner, newOwner);
        vm.prank(owner);
        policy.transferOwnership(newOwner);
        assertEq(policy.pendingOwner(), newOwner);
        assertEq(policy.owner(), owner);

        vm.expectEmit(address(policy));
        emit OwnershipTransferred(owner, newOwner);
        vm.prank(newOwner);
        policy.acceptOwnership();
        assertEq(policy.owner(), newOwner);
    }
}
